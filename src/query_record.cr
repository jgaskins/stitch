require "./query_value"

module Stitch
  struct QueryRecord
    def initialize(@relation : String)
    end

    macro method_missing(call)
      QueryValue.new("#{@relation}.{{call.id}}")
    end
  end
end
