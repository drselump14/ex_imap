defmodule ExImap.RightsHelpersTest do
  use ExUnit.Case, async: true

  alias ExImap.{
    GetMetadataDepth,
    GetMetadataOptions,
    RightSet,
    RightsIdentifier,
    Sort,
    SortCriterion,
    Thread
  }

  describe "RightSet" do
    test "all standard rights" do
      assert RightSet.all() == "lrswipcda"
    end

    test "add preserves existing order and skips duplicates" do
      assert RightSet.add("lr", "rwi") == "lrwi"
      assert RightSet.add(nil, "lr") == "lr"
      assert RightSet.add("lr", nil) == "lr"
      assert RightSet.add("", "lrsw") == "lrsw"
    end

    test "remove drops rights and preserves the rest in order" do
      assert RightSet.remove("lrswip", "sw") == "lrip"
      assert RightSet.remove(nil, "lr") == ""
      assert RightSet.remove("lr", nil) == "lr"
    end

    test "equal? ignores order and duplicates but not missing rights" do
      assert RightSet.equal?("lr", "rl")
      assert RightSet.equal?("llrr", "lr")
      assert RightSet.equal?(nil, "")
      refute RightSet.equal?("lr", "l")
      refute RightSet.equal?("lr", "lri")
    end

    test "format for replace, add and remove" do
      assert RightSet.format(:replace, "lr") == "lr"
      assert RightSet.format(:add, "wi") == "+wi"
      assert RightSet.format(:remove, "wi") == "-wi"
      assert RightSet.format(nil, "lr") == "lr"
      assert RightSet.format(:replace, nil) == ""
      assert_raise ArgumentError, fn -> RightSet.format(:bogus, "lr") end
    end
  end

  describe "RightsIdentifier" do
    test "anyone and usernames" do
      assert RightsIdentifier.anyone() == "anyone"
      assert RightsIdentifier.anyone?("anyone")
      refute RightsIdentifier.anyone?("alice")
      assert RightsIdentifier.username("alice") == {:ok, "alice"}
      assert RightsIdentifier.username("anyone") == {:error, :reserved}
      assert RightsIdentifier.username("-admin") == {:error, :reserved}
    end
  end

  describe "GetMetadataDepth" do
    test "formats values and validates" do
      assert GetMetadataDepth.format(0) == "0"
      assert GetMetadataDepth.format(1) == "1"
      assert GetMetadataDepth.format(-1) == "infinity"
      assert GetMetadataDepth.format(:zero) == "0"
      assert GetMetadataDepth.format(:one) == "1"
      assert GetMetadataDepth.format(:infinity) == "infinity"
      assert GetMetadataDepth.format("0") == "0"
      assert GetMetadataDepth.format("1") == "1"
      assert GetMetadataDepth.format("infinity") == "infinity"
      assert GetMetadataDepth.valid?(1)
      refute GetMetadataDepth.valid?(2)
      refute GetMetadataDepth.valid?(:bogus)
      assert_raise ArgumentError, fn -> GetMetadataDepth.format(2) end
    end
  end

  describe "GetMetadataOptions" do
    test "builds from keyword, map and struct" do
      assert %GetMetadataOptions{max_size: 10, depth: 1} =
               GetMetadataOptions.new(max_size: 10, depth: 1)

      assert %GetMetadataOptions{max_size: nil, depth: :infinity} =
               GetMetadataOptions.new(%{depth: :infinity})

      opts = %GetMetadataOptions{max_size: 0, depth: -1}
      assert GetMetadataOptions.new(opts) == opts
      assert GetMetadataOptions.new([]) == %GetMetadataOptions{}
    end
  end

  describe "Sort" do
    test "keys are validated and normalised" do
      assert Sort.key(:date) == "DATE"
      assert Sort.key("from") == "FROM"
      assert Sort.keys() == ~w(ARRIVAL CC DATE FROM SIZE SUBJECT TO)
      assert_raise ArgumentError, fn -> Sort.key(:bogus) end
    end

    test "encodes criteria forms" do
      criteria = [
        :date,
        {:subject, true},
        {:reverse, :from},
        %SortCriterion{key: :cc, reverse: true},
        %{key: "to", reverse: false},
        "SIZE"
      ]

      assert IO.iodata_to_binary(Sort.encode_criteria(criteria)) ==
               "DATE REVERSE SUBJECT REVERSE FROM REVERSE CC TO SIZE"

      assert Sort.encode_criteria([]) == []
      assert_raise ArgumentError, fn -> Sort.encode_criteria([{:date, :bogus}]) end
      assert_raise ArgumentError, fn -> Sort.encode_criteria(:date) end
    end
  end

  describe "Thread" do
    test "algorithms are validated and normalised" do
      assert Thread.algorithm(:orderedsubject) == "ORDEREDSUBJECT"
      assert Thread.algorithm(:ordered_subject) == "ORDEREDSUBJECT"
      assert Thread.algorithm(:references) == "REFERENCES"
      assert Thread.algorithm("references") == "REFERENCES"
      assert Thread.algorithms() == ~w(ORDEREDSUBJECT REFERENCES)
      assert_raise ArgumentError, fn -> Thread.algorithm(:bogus) end
    end
  end
end
