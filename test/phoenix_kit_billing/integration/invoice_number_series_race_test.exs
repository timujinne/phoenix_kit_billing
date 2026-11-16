defmodule PhoenixKitBilling.Integration.InvoiceNumberSeriesRaceTest do
  @moduledoc """
  Invoice number series under real concurrency. The sandbox shares one
  connection, so tasks inside it only take turns; these tests leave it
  (`:auto` mode) and use separate connections that really race for the
  counter row, then delete what they committed. `async: false`: it changes the
  sandbox mode for the whole run.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Invoice
  alias PhoenixKitBilling.Order
  alias PhoenixKitBilling.Test.Repo

  @sequences "phoenix_kit_billing_number_sequences"

  setup do
    Sandbox.mode(Repo, :auto)
    PhoenixKit.Settings.update_setting("billing_enabled", "true")
    Repo.delete_all(from(s in @sequences))

    {:ok, user} =
      Auth.register_user(%{
        "email" => "series-#{System.unique_integer([:positive])}@example.com",
        "password" => "password1234567"
      })

    {:ok, order} =
      Billing.create_order(user, %{
        "total" => Decimal.new("10.00"),
        "currency" => "EUR",
        "status" => "pending",
        "billing_snapshot" => %{"email" => "buyer@example.com"}
      })

    on_exit(fn ->
      Repo.delete_all(from(i in Invoice, where: i.user_uuid == ^user.uuid))
      Repo.delete_all(from(o in Order, where: o.user_uuid == ^user.uuid))
      Repo.delete_all(from(s in @sequences))
      Repo.delete_all(from(u in User, where: u.uuid == ^user.uuid))
      Sandbox.mode(Repo, :manual)
    end)

    %{user: user, order: order}
  end

  defp parallel(count, fun) do
    1..count
    |> Enum.map(fn n -> Task.async(fn -> fun.(n) end) end)
    |> Enum.map(&Task.await(&1, 30_000))
  end

  defp year, do: Date.utc_today().year

  defp numbers(results) do
    assert Enum.all?(results, &match?({:ok, _}, &1))
    results |> Enum.map(fn {:ok, invoice} -> invoice.invoice_number end) |> Enum.sort()
  end

  defp expected(prefix, range),
    do: for(n <- range, do: "#{prefix}-#{year()}-#{String.pad_leading(to_string(n), 4, "0")}")

  defp last_value(scope) do
    Repo.one(
      from(s in @sequences,
        where: s.scope == ^scope and s.year == ^year(),
        select: s.last_value
      )
    )
  end

  test "concurrent creates in one series get distinct consecutive numbers, the first of the year among them",
       %{order: order} do
    series = [key: "acme", prefix: "AC"]

    # No counter row yet: every task races to create it.
    first =
      parallel(8, fn _ -> Billing.create_invoice_from_order(order, number_series: series) end)

    assert numbers(first) == expected("AC", 1..8)

    # The row exists: every task races for its lock.
    second =
      parallel(8, fn _ -> Billing.create_invoice_from_order(order, number_series: series) end)

    assert numbers(first ++ second) == expected("AC", 1..16)
    assert last_value("invoice:acme") == 16
  end

  test "concurrent standalone invoices in one series get distinct consecutive numbers",
       %{user: user} do
    attrs = %{
      total: Decimal.new("10.00"),
      currency: "EUR",
      billing_details: %{"email" => "b@example.com"}
    }

    results =
      parallel(8, fn _ ->
        Billing.create_invoice(user, attrs, number_series: [key: "acme", prefix: "AC"])
      end)

    assert numbers(results) == expected("AC", 1..8)
  end

  test "two series and the default one race without touching each other's numbers",
       %{order: order} do
    results =
      parallel(12, fn n ->
        case rem(n, 3) do
          0 ->
            {:acme,
             Billing.create_invoice_from_order(order, number_series: [key: "acme", prefix: "AC"])}

          1 ->
            {:beta,
             Billing.create_invoice_from_order(order, number_series: [key: "beta", prefix: "BX"])}

          2 ->
            {:default, Billing.create_invoice_from_order(order)}
        end
      end)

    by_series = Enum.group_by(results, &elem(&1, 0), &elem(&1, 1))

    assert numbers(by_series.acme) == expected("AC", 1..4)
    assert numbers(by_series.beta) == expected("BX", 1..4)
    assert numbers(by_series.default) == expected("INV", 1..4)
  end

  test "a create queues behind another transaction that holds the series' row", %{order: order} do
    test_pid = self()
    series = [key: "acme", prefix: "AC"]

    first =
      Task.async(fn ->
        Repo.transaction(fn ->
          {:ok, invoice} = Billing.create_invoice_from_order(order, number_series: series)
          send(test_pid, {:first_inserted, invoice})

          receive do
            :commit -> invoice
          end
        end)
      end)

    assert_receive {:first_inserted, first_invoice}, 5_000

    second = Task.async(fn -> Billing.create_invoice_from_order(order, number_series: series) end)

    # The second create is stuck on the first one's uncommitted counter row,
    # and a create of the default series is not.
    :ok = wait_until_a_backend_waits_on_a_lock()
    assert {:ok, default} = Billing.create_invoice_from_order(order)
    assert default.invoice_number == hd(expected("INV", 1..1))

    send(first.pid, :commit)

    assert {:ok, ^first_invoice} = Task.await(first, 30_000)
    assert {:ok, second_invoice} = Task.await(second, 30_000)
    assert first_invoice.invoice_number == hd(expected("AC", 1..1))
    assert second_invoice.invoice_number == hd(expected("AC", 2..2))
  end

  defp wait_until_a_backend_waits_on_a_lock(attempts \\ 200) do
    waiting =
      Repo.query!("""
      SELECT count(*) FROM pg_stat_activity
      WHERE datname = current_database() AND wait_event_type = 'Lock'
      """).rows

    cond do
      waiting != [[0]] ->
        :ok

      attempts == 0 ->
        flunk("no create ever waited on the counter row")

      true ->
        receive do
        after
          25 -> wait_until_a_backend_waits_on_a_lock(attempts - 1)
        end
    end
  end
end
