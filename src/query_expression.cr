require "./types"

module Stitch
  # A fragment of SQL along with the values it binds. `expression` contains one
  # `?` placeholder for each of the `values`, in the same order.
  struct QueryExpression
    getter expression : String
    getter values : Array(Value)

    # Matches placeholders, capturing the number if there is one, as well as the
    # places where something that looks like a placeholder isn't one: string
    # literals, quoted identifiers, and comments.
    private PLACEHOLDER = %r{
      '[^']*(?:''[^']*)*' | "[^"]*(?:""[^"]*)*" | --[^\n]* | /\*.*?\*/ |
      (?:(?<![\w$])\$|\?)(\d+) | \?
    }mx

    # Parse a SQL fragment written by hand. Its placeholders can either be `?`,
    # which use the `values` in order, or numbered, where `$1` or `?1` is the
    # first value, and can be in any order and used more than once.
    #
    # Raises `ArgumentError` if the placeholders don't match up with the values.
    def self.parse(sql : String, values : Array = [] of Value) : self
      bound = [] of Value
      positional = 0
      numbered = 0

      expression = sql.gsub(PLACEHOLDER) do |token, match|
        if number = match[1]?
          index = number.to_i? || 0
          unless 1 <= index <= values.size
            raise ArgumentError.new("SQL fragment #{sql.inspect} uses #{token}, but the number of values given is #{values.size}")
          end
          numbered += 1
          bound << values[index - 1].as(Value)
          "?"
        else
          positional += 1 if token == "?"
          token
        end
      end

      if numbered > 0
        if positional > 0
          raise ArgumentError.new("SQL fragment #{sql.inspect} mixes numbered placeholders with unnumbered ones")
        end
      elsif positional == values.size
        values.each { |value| bound << value.as(Value) }
      else
        raise ArgumentError.new("SQL fragment #{sql.inspect} has #{positional} placeholders, but the number of values given is #{values.size}")
      end

      new expression, bound
    end

    def self.new(lhs, comparator, rhs, values : Array(Value))
      new("#{lhs} #{comparator} #{rhs}", values)
    end

    def initialize(@expression, @values = [] of Value)
    end

    def &(other : self) : self
      values = @values + other.values
      self.class.new("(#{to_sql})", "AND", "(#{other.to_sql})", values)
    end

    def |(other : self) : self
      values = @values + other.values
      self.class.new("(#{to_sql})", "OR", "(#{other.to_sql})", values)
    end

    # Write the SQL to `io`, adding the values it binds to `args`. Rendering every
    # part of a query this way keeps `args` in the same order as the placeholders.
    def to_sql(io : IO, args : Array(Value)) : Nil
      io << expression
      args.concat values
    end

    def to_sql(io)
      io << expression
    end

    def to_sql
      expression
    end
  end
end
