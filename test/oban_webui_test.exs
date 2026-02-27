defmodule ObanWebUI.FiltersTest do
  use ExUnit.Case, async: true

  alias ObanWebUI.Filters

  test "from_params normalizes values and defaults" do
    params = %{
      "state" => "executing",
      "queue" => "mailers",
      "worker" => "MyApp.Worker",
      "search" => "user_id",
      "page" => "3",
      "page_size" => "50"
    }

    assert Filters.from_params(params) == %{
             state: "executing",
             queue: "mailers",
             worker: "MyApp.Worker",
             search: "user_id",
             page: 3,
             page_size: 50
           }
  end

  test "from_params falls back for invalid values" do
    params = %{
      "state" => "bad_state",
      "queue" => "  ",
      "worker" => "",
      "search" => nil,
      "page" => "-5",
      "page_size" => "abc"
    }

    assert Filters.from_params(params, 25) == %{
             state: "all",
             queue: nil,
             worker: nil,
             search: nil,
             page: 1,
             page_size: 25
           }
  end

  test "to_params drops empty values and stringifies integers" do
    filters = %{
      state: "available",
      queue: nil,
      worker: "",
      search: "example",
      page: 2,
      page_size: 25
    }

    assert Filters.to_params(filters) == %{
             "state" => "available",
             "search" => "example",
             "page" => "2",
             "page_size" => "25"
           }
  end
end
