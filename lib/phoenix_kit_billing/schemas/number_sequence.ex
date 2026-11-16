defmodule PhoenixKitBilling.NumberSequence do
  @moduledoc """
  The counter behind order, invoice, receipt and transaction numbers: the last
  value handed out for a scope in a year.

  A scope is `"order"`, `"invoice"`, `"receipt"` or `"transaction"`, or
  `"invoice:" <> key` for an invoice series of the host's (the `:number_series`
  option of `PhoenixKitBilling.create_invoice_from_order/2`; the key is at most
  24 characters, so the scope fits the column's 32).

  The context takes the next value inside the transaction that inserts the row
  using it (see `PhoenixKitBilling`), so nothing else reads or writes this
  table. Created by migration V7.
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key false

  schema "phoenix_kit_billing_number_sequences" do
    field(:scope, :string, primary_key: true)
    field(:year, :integer, primary_key: true)
    field(:last_value, :integer)
    field(:updated_at, :utc_datetime)
  end
end
