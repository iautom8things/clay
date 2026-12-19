defmodule Clay.Billing.CatalogTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Billing.Catalog

  test "quantities keep one decimal place and never round a balance up" do
    assert Catalog.quantity("96.347291833") == "96.3 credits"
    assert Catalog.quantity("19.99") == "19.9 credits"
    assert Catalog.quantity("0.041141667") == "0 credits"
    assert Catalog.quantity("1.04") == "1 credit"
    assert Catalog.quantity("100") == "100 credits"
    assert Catalog.quantity("27.5", :fit) == "27.5 fit credits"
  end
end
