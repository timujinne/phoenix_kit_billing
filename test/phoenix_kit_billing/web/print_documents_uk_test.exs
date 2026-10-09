defmodule PhoenixKitBilling.Web.PrintDocumentsUkTest do
  @moduledoc """
  The printable invoice and receipt in Ukrainian: labels, the seller and the
  customer, the date and the Ukrainian address order.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  setup %{conn: conn} do
    Settings.update_json_setting("company_info", %{
      "name" => "ФОП Тестовий Продавець",
      "address_line1" => "вул. Тестова, 1",
      "city" => "м. Полтава",
      "postal_code" => "36000",
      "country" => "UA",
      "registration_number" => "1234567890"
    })

    user = fixture_user()
    scope = fake_scope(user_uuid: user.uuid, email: user.email)
    conn = conn |> put_test_scope(scope) |> put_test_locale("uk")

    {:ok, invoice} =
      Billing.create_invoice(user.uuid, %{
        total: Decimal.new("150.00"),
        currency: "UAH",
        billing_details: %{
          "type" => "individual",
          "first_name" => "Олена",
          "last_name" => "Покупець",
          "city" => "м. Київ",
          "postal_code" => "01001",
          "address_line1" => "вул. Покупця, 2",
          "country" => "UA"
        }
      })

    {:ok, invoice, _} =
      Billing.send_invoice(invoice, to_email: "customer@example.com", send_email: false)

    {:ok, conn: conn, invoice: invoice}
  end

  defp text(html, selector) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  test "the invoice is in Ukrainian", %{conn: conn, invoice: invoice} do
    {:ok, _view, html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}/print")

    month =
      Enum.at(
        ~w(січня лютого березня квітня травня червня липня серпня вересня жовтня листопада грудня),
        invoice.inserted_at.month - 1
      )

    assert text(html, "#document-title") == "Рахунок"
    assert text(html, "#print-button") == "Друкувати рахунок"
    assert text(html, "#document-seller") =~ "Постачальник"
    assert text(html, "#document-seller") =~ "36000, м. Полтава, вул. Тестова, 1 Україна"
    assert text(html, "#document-customer") =~ "Платник"
    assert text(html, "#document-customer") =~ "01001, м. Київ, вул. Покупця, 2"
    assert text(html, "#document-details") =~ "#{invoice.inserted_at.day} #{month}"
    refute html =~ "Bill To"
  end

  test "the receipt is in Ukrainian", %{conn: conn, invoice: invoice} do
    {:ok, invoice} = Billing.mark_invoice_paid(invoice)

    {:ok, _view, html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}/receipt")

    assert text(html, "#document-title") == "Квитанція"
    assert text(html, "#document-seller") =~ "Отримувач"
    assert text(html, "#document-customer") =~ "Платник"
    refute html =~ "Payment Confirmed"
  end
end
