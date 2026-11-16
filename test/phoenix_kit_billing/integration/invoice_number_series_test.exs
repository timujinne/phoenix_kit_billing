defmodule PhoenixKitBilling.Integration.InvoiceNumberSeriesTest do
  @moduledoc """
  `number_series: [key: ..., prefix: ...]` on `create_invoice_from_order/2` and
  `create_invoice/3`: an invoice number from a counter of its own (one per
  series key and year, scope `"invoice:" <> key`), with the semantics of the
  default series - taken in the insert's transaction, given back by a rollback,
  skipping a taken number, lifted by a supplied one.

  `async: false`: the counter rows are global, and a create holds its row until
  its transaction ends.
  """

  use PhoenixKitBilling.DataCase, async: false

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Invoice
  alias PhoenixKitBilling.Test.NumberClock

  @sequences "phoenix_kit_billing_number_sequences"

  setup do
    # Rolled back with the test's sandbox transaction.
    Repo.delete_all(from(s in @sequences))
    user = fixture_user()
    %{user: user, order: new_order(user)}
  end

  # At runtime: a module attribute would freeze the year at compile time.
  defp year, do: Date.utc_today().year

  defp number(prefix, n, year \\ year()),
    do: "#{prefix}-#{year}-#{String.pad_leading(to_string(n), 4, "0")}"

  defp last_value(scope, year \\ year()) do
    Repo.one(
      from(s in @sequences, where: s.scope == ^scope and s.year == ^year, select: s.last_value)
    )
  end

  # The invoice counters (the order's own counter is not what is looked at).
  defp scopes do
    Repo.all(
      from(s in @sequences,
        where: like(s.scope, "invoice%"),
        distinct: true,
        order_by: s.scope,
        select: s.scope
      )
    )
  end

  defp new_order(user, status \\ "pending") do
    {:ok, order} =
      Billing.create_order(user, %{
        "total" => Decimal.new("10.00"),
        "currency" => "EUR",
        "status" => status,
        "billing_snapshot" => %{"email" => "buyer@example.com"}
      })

    order
  end

  defp acme(extra \\ []), do: Keyword.merge([number_series: [key: "acme", prefix: "AC"]], extra)

  defp series(order, series, extra \\ []) do
    assert {:ok, invoice} =
             Billing.create_invoice_from_order(order, [number_series: series] ++ extra)

    invoice.invoice_number
  end

  defp default(order) do
    assert {:ok, invoice} = Billing.create_invoice_from_order(order)
    invoice.invoice_number
  end

  # A row with a number made outside every counter: the number is supplied, and
  # a supplied number of another shape lifts nothing.
  defp plant(order, number) do
    assert {:ok, _invoice} = Billing.create_invoice_from_order(order, invoice_number: number)
  end

  defp standalone(user, attrs \\ %{}, opts \\ []) do
    Billing.create_invoice(
      user,
      Map.merge(
        %{
          total: Decimal.new("10.00"),
          currency: "EUR",
          billing_details: %{"email" => "b@example.com"}
        },
        attrs
      ),
      opts
    )
  end

  describe "numbers" do
    test "<prefix>-<year>-<NNNN>, independent per series and from the default one", %{
      order: order
    } do
      acme = [key: "acme", prefix: "AC"]
      beta = [key: "beta", prefix: "BX"]

      assert default(order) == number("INV", 1)
      assert series(order, acme) == number("AC", 1)
      assert series(order, acme) == number("AC", 2)
      assert series(order, beta) == number("BX", 1)
      assert default(order) == number("INV", 2)
      assert series(order, acme) == number("AC", 3)
      assert series(order, beta) == number("BX", 2)
      assert default(order) == number("INV", 3)

      assert {last_value("invoice:acme"), last_value("invoice:beta"), last_value("invoice")} ==
               {3, 2, 3}
    end

    test "the default counter does not move when a series is used, and vice versa", %{
      order: order
    } do
      assert default(order) == number("INV", 1)
      assert last_value("invoice") == 1

      for n <- 1..3, do: assert(series(order, key: "acme", prefix: "AC") == number("AC", n))
      assert last_value("invoice") == 1
      assert last_value("invoice:acme") == 3

      assert default(order) == number("INV", 2)
      assert last_value("invoice:acme") == 3
      assert last_value("invoice") == 2
    end

    test "a series used first leaves the default counter without a row", %{order: order} do
      series(order, key: "acme", prefix: "AC")

      assert scopes() == ["invoice:acme"]
    end

    test "a series is one counter per key and year, with a row of its own for each year", %{
      order: order
    } do
      assert series(order, key: "acme", prefix: "AC") == number("AC", 1)

      NumberClock.set([Date.new!(year() + 1, 1, 1)])
      assert series(order, key: "acme", prefix: "AC") == number("AC", 1, year() + 1)

      assert {last_value("invoice:acme"), last_value("invoice:acme", year() + 1)} == {1, 1}
    end

    test "changing a series' prefix carries its sequence on", %{order: order} do
      assert series(order, key: "acme", prefix: "AC") == number("AC", 1)
      assert series(order, key: "acme", prefix: "AC") == number("AC", 2)

      assert series(order, key: "acme", prefix: "ACME") == number("ACME", 3)
      assert series(order, key: "acme", prefix: "AC") == number("AC", 4)
      assert last_value("invoice:acme") == 4
    end

    test "a series may share the default prefix, the counters stay apart", %{order: order} do
      assert series(order, key: "main", prefix: "INV") == number("INV", 1)
      assert default(order) == number("INV", 2)
    end

    test "a standalone invoice takes its number from the same series counter", %{
      user: user,
      order: order
    } do
      assert {:ok, plain} = standalone(user)
      assert plain.invoice_number == number("INV", 1)

      assert series(order, key: "acme", prefix: "AC") == number("AC", 1)

      assert {:ok, standalone} = standalone(user, %{}, number_series: [key: "acme", prefix: "AC"])
      assert standalone.invoice_number == number("AC", 2)

      assert {:ok, other} = standalone(user, %{}, number_series: [key: "beta", prefix: "BX"])
      assert other.invoice_number == number("BX", 1)

      assert {:ok, plain} = standalone(user)
      assert plain.invoice_number == number("INV", 2)
    end

    test "a standalone invoice with string keys takes it too", %{user: user} do
      assert {:ok, invoice} =
               Billing.create_invoice(
                 user,
                 %{
                   "total" => Decimal.new("10.00"),
                   "currency" => "EUR",
                   "billing_details" => %{"email" => "b@example.com"}
                 },
                 number_series: [key: "acme", prefix: "AC"]
               )

      assert invoice.invoice_number == number("AC", 1)
    end

    test "a nil number_series is the default series", %{order: order} do
      assert {:ok, invoice} = Billing.create_invoice_from_order(order, number_series: nil)
      assert invoice.invoice_number == number("INV", 1)
      assert scopes() == ["invoice"]
    end

    test "the longest key and prefix fit", %{order: order} do
      key = String.duplicate("k", 24)
      prefix = String.duplicate("P", 20)

      assert series(order, key: key, prefix: prefix) == number(prefix, 1)
      assert last_value("invoice:" <> key) == 1
    end

    test "a prefix with characters a pattern would read is taken literally", %{order: order} do
      prefix = "A.+B(1)"

      assert series(order, key: "odd", prefix: prefix) == number(prefix, 1)
      plant(order, number("AXXB(1)", 40))

      # Nothing but the literal prefix counts for the seed or the skip.
      Repo.delete_all(from(s in @sequences))
      assert series(order, key: "odd", prefix: prefix) == number(prefix, 2)
    end

    test "a receipt of a series invoice is numbered from the receipt counter", %{
      order: order
    } do
      {:ok, invoice} = Billing.create_invoice_from_order(order, acme())
      {:ok, sent} = invoice |> Ecto.Changeset.change(%{status: "sent"}) |> Repo.update()

      assert {:ok, paid} = Billing.mark_invoice_paid(sent)
      assert paid.invoice_number == number("AC", 1)
      assert paid.receipt_number == number("RCP", 1)
      assert last_value("receipt") == 1
    end
  end

  describe "the insert's transaction" do
    test "a rollback of the caller's transaction gives the number back", %{order: order} do
      assert {:error, :undo} =
               Repo.transaction(fn ->
                 assert series(order, key: "acme", prefix: "AC") == number("AC", 1)
                 assert series(order, key: "acme", prefix: "AC") == number("AC", 2)
                 Repo.rollback(:undo)
               end)

      assert last_value("invoice:acme") == nil
      assert series(order, key: "acme", prefix: "AC") == number("AC", 1)
    end

    test "an invoice that fails its changeset takes no number", %{order: order} do
      assert {:error, %Ecto.Changeset{action: :insert}} =
               Billing.create_invoice_from_order(%{order | total: nil}, acme())

      assert {:error, %Ecto.Changeset{action: :insert}} =
               standalone(order.user_uuid, %{total: Decimal.new("-1")},
                 number_series: [key: "acme", prefix: "AC"]
               )

      assert scopes() == []
      assert series(order, key: "acme", prefix: "AC") == number("AC", 1)
    end

    test "a refused order takes no number either", %{user: user} do
      order = new_order(user, "draft")
      {:ok, _trashed} = Billing.trash_order(order)

      # The struct is stale: the guard on the locked row refuses it.
      assert {:error, :order_trashed} = Billing.create_invoice_from_order(order, acme())
      assert scopes() == []
    end
  end

  describe "a taken number" do
    test "is skipped, the counter lifted to the highest number of the series' shape", %{
      order: order
    } do
      assert series(order, key: "acme", prefix: "AC") == number("AC", 1)

      for n <- [2, 3, 4], do: plant(order, number("AC", n))
      # Another prefix is not the series' shape.
      plant(order, number("AB", 90))

      assert series(order, key: "acme", prefix: "AC") == number("AC", 5)
      assert last_value("invoice:acme") == 5
      assert last_value("invoice") == nil
    end

    test "is skipped by a standalone invoice as well", %{user: user, order: order} do
      assert series(order, key: "acme", prefix: "AC") == number("AC", 1)
      plant(order, number("AC", 2))

      assert {:ok, invoice} = standalone(user, %{}, number_series: [key: "acme", prefix: "AC"])
      assert invoice.invoice_number == number("AC", 3)
    end

    test "a run longer than the attempts is stepped over at once by the lift", %{order: order} do
      assert series(order, key: "acme", prefix: "AC") == number("AC", 1)
      for n <- 2..30, do: plant(order, number("AC", n))

      # The first miss lifts the counter to the highest number there (30); taken
      # one at a time, the run would use up every attempt and fail.
      assert series(order, key: "acme", prefix: "AC") == number("AC", 31)
      assert last_value("invoice:acme") == 31
    end
  end

  describe "a supplied invoice_number" do
    test "wins, and of the series' shape lifts its counter without using a value", %{
      order: order
    } do
      assert series(order, [key: "acme", prefix: "AC"], invoice_number: number("AC", 7)) ==
               number("AC", 7)

      assert last_value("invoice:acme") == 7
      assert series(order, key: "acme", prefix: "AC") == number("AC", 8)
    end

    test "behind the counter leaves it alone", %{order: order} do
      for n <- 1..3, do: assert(series(order, key: "acme", prefix: "AC") == number("AC", n))
      Repo.delete_all(from(i in Invoice, where: i.invoice_number == ^number("AC", 2)))

      series(order, [key: "acme", prefix: "AC"], invoice_number: number("AC", 2))
      assert last_value("invoice:acme") == 3
    end

    test "of another shape takes nothing from any counter", %{order: order} do
      assert series(order, [key: "acme", prefix: "AC"], invoice_number: "OWN-1") == "OWN-1"

      assert series(order, [key: "acme", prefix: "AC"], invoice_number: number("INV", 50)) ==
               number("INV", 50)

      assert series(order, [key: "acme", prefix: "AC"], invoice_number: "AC-#{year()}-7") ==
               "AC-#{year()}-7"

      assert scopes() == []
    end

    test "of the series' shape does not lift the default counter", %{order: order} do
      default(order)

      series(order, [key: "acme", prefix: "AC"], invoice_number: number("AC", 7))
      assert last_value("invoice") == 1
      assert default(order) == number("INV", 2)
    end

    test "a blank one is a generated number", %{order: order} do
      assert series(order, [key: "acme", prefix: "AC"], invoice_number: "  ") == number("AC", 1)
    end

    test "a standalone invoice lifts the series' counter too", %{user: user} do
      assert {:ok, invoice} =
               standalone(user, %{invoice_number: number("AC", 12)},
                 number_series: [key: "acme", prefix: "AC"]
               )

      assert invoice.invoice_number == number("AC", 12)
      assert last_value("invoice:acme") == 12
    end

    test "that is taken is an error, not a raise", %{order: order} do
      plant(order, number("AC", 3))

      assert {:error, changeset} =
               Billing.create_invoice_from_order(
                 order,
                 acme(invoice_number: number("AC", 3))
               )

      assert %{invoice_number: [_]} = errors_on(changeset)
    end

    test "lifts a year with no row to the highest number already there", %{order: order} do
      plant(order, number("AC", 5))

      series(order, [key: "acme", prefix: "AC"], invoice_number: number("AC", 3))
      assert last_value("invoice:acme") == 5
    end
  end

  describe "the seed of a series' counter" do
    test "is the highest number of the year with the series' prefix, nothing else", %{
      order: order
    } do
      plant(order, number("AC", 5))
      plant(order, number("AC", 3))
      # Not the series: another prefix, the default one, another year, a shorter run.
      plant(order, number("ACX", 99))
      plant(order, number("INV", 900))
      plant(order, number("AC", 200, year() - 1))
      plant(order, "AC-#{year()}-7")
      # More rows than the highest number, which a count of rows would reach.
      for n <- 1..8, do: plant(order, "LEGACY-#{n}")

      assert series(order, key: "acme", prefix: "AC") == number("AC", 6)
      assert last_value("invoice:acme") == 6
      assert last_value("invoice") == 900
    end

    test "starts at 0001 when nothing of the series is there", %{order: order} do
      for n <- 1..3, do: plant(order, "LEGACY-#{n}")
      plant(order, number("INV", 4))

      assert series(order, key: "acme", prefix: "AC") == number("AC", 1)
    end

    test "follows the series' current prefix", %{order: order} do
      plant(order, number("AC", 5))
      plant(order, number("ACME", 9))

      assert series(order, key: "acme", prefix: "ACME") == number("ACME", 10)
    end

    test "is read again for a new year only", %{order: order} do
      plant(order, number("AC", 5))
      assert series(order, key: "acme", prefix: "AC") == number("AC", 6)

      # The counter row exists now: a number planted later is met by the skip,
      # not by the seed.
      plant(order, number("AC", 9))
      assert series(order, key: "acme", prefix: "AC") == number("AC", 7)
    end
  end

  describe "an invalid number_series" do
    @invalid [
      "key is uppercase": [key: "Acme", prefix: "AC"],
      "key is empty": [key: "", prefix: "AC"],
      "key has a space": [key: "ac me", prefix: "AC"],
      "key has a colon": [key: "a:b", prefix: "AC"],
      "key starts with a dash": [key: "-acme", prefix: "AC"],
      "key starts with an underscore": [key: "_acme", prefix: "AC"],
      "key is too long": [key: String.duplicate("a", 25), prefix: "AC"],
      "key is an atom": [key: :acme, prefix: "AC"],
      "key is nil": [key: nil, prefix: "AC"],
      "key is a number": [key: 1, prefix: "AC"],
      "key has a trailing newline": [key: "acme\n", prefix: "AC"],
      "prefix is empty": [key: "acme", prefix: ""],
      "prefix is blank": [key: "acme", prefix: "   "],
      "prefix has a space": [key: "acme", prefix: "A C"],
      "prefix has a newline": [key: "acme", prefix: "AC\n"],
      "prefix is too long": [key: "acme", prefix: String.duplicate("P", 21)],
      "prefix is nil": [key: "acme", prefix: nil],
      "prefix is an atom": [key: "acme", prefix: :AC],
      "prefix is not valid text": [key: "acme", prefix: <<0xFF, 0xFE>>],
      "prefix has a null byte": [key: "acme", prefix: <<65, 0, 66>>],
      "prefix is missing": [key: "acme"],
      "key is missing": [prefix: "AC"],
      "a key is repeated": [key: "acme", key: "beta", prefix: "AC"],
      "an option is unknown": [key: "acme", prefix: "AC", start: 100],
      "it is empty": [],
      "it is a map": %{key: "acme", prefix: "AC"},
      "it is a string": "acme",
      "it is a tuple": {"acme", "AC"},
      "it is false": false
    ]

    for {reason, series} <- @invalid do
      test "#{reason}: refused with nothing written", %{user: user, order: order} do
        series = unquote(Macro.escape(series))
        invoices = Repo.aggregate(Invoice, :count)

        assert {:error, :invalid_number_series} =
                 Billing.create_invoice_from_order(order, number_series: series)

        assert {:error, :invalid_number_series} =
                 standalone(user, %{}, number_series: series)

        assert Repo.aggregate(Invoice, :count) == invoices
        assert scopes() == []
      end
    end

    test "is refused before a supplied number or an invalid changeset is looked at", %{
      order: order
    } do
      assert {:error, :invalid_number_series} =
               Billing.create_invoice_from_order(
                 %{order | total: nil},
                 number_series: [key: "Bad", prefix: "AC"],
                 invoice_number: number("AC", 3)
               )

      assert scopes() == []
    end

    test "leaves the caller's transaction usable", %{user: user, order: order} do
      assert {:ok, {refusals, invoice}} =
               Repo.transaction(fn ->
                 refusals = [
                   Billing.create_invoice_from_order(order,
                     number_series: [key: "A", prefix: "AC"]
                   ),
                   Billing.create_invoice_from_order(order,
                     number_series: [key: "a", prefix: " "]
                   ),
                   standalone(user, %{}, number_series: [key: "", prefix: "AC"])
                 ]

                 {:ok, invoice} = Billing.create_invoice_from_order(order, acme())
                 {refusals, invoice}
               end)

      assert refusals == List.duplicate({:error, :invalid_number_series}, 3)
      assert invoice.invoice_number == number("AC", 1)
      assert Billing.get_invoice!(invoice.uuid)
    end
  end
end
