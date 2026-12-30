require "uuid"

module Stitch
  alias Value = Nil |
                Bool |
                String |
                Slice(UInt8) |
                Int8 | Int16 | Int32 | Int64 |
                Float32 | Float64 |
                Time |
                UUID
end
