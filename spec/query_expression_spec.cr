require "./spec_helper"

private def parse(sql, values = [] of Stitch::Value)
  expression = Stitch::QueryExpression.parse(sql, values)
  {expression.to_sql, expression.values}
end

describe Stitch::QueryExpression do
  describe ".parse" do
    it "uses the values in order for unnumbered placeholders" do
      parse("a = ? AND b = ?", [1, "x"]).should eq({"a = ? AND b = ?", [1, "x"]})
      parse("a IS NULL").should eq({"a IS NULL", [] of Stitch::Value})
    end

    it "resolves numbered placeholders" do
      parse("a = $2 AND b = $1", [1, "x"]).should eq({"a = ? AND b = ?", ["x", 1]})
      parse("a = $1 OR b = $1", ["x"]).should eq({"a = ? OR b = ?", ["x", "x"]})
      parse("a = ?2 AND b = ?1", [1, 2]).should eq({"a = ? AND b = ?", [2, 1]})

      values = (1..10).to_a
      parse("a = $10 AND b = $1", values).last.should eq [10, 1]
    end

    it "ignores anything inside literals, quoted identifiers, and comments" do
      sql = %{a = 'it''s ? $1' AND "b?$2" = ? /* why? \n $3 */ AND c$4 = 1 -- huh?}
      parse(sql, ["x"]).should eq({sql, ["x"]})
    end

    it "raises when placeholders and values don't match up" do
      expect_raises(ArgumentError, "$2") { parse("a = $2", [1]) }
      expect_raises(ArgumentError, "$0") { parse("a = $0", [1]) }
      expect_raises(ArgumentError, "2 placeholders") { parse("a = ? AND b = ?", [1]) }
      expect_raises(ArgumentError, "0 placeholders") { parse("a = 1", [1]) }
      expect_raises(ArgumentError, "mixes") { parse("a = ? AND b = $1", [1]) }
    end
  end
end
