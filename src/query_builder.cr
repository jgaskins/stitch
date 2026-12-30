require "db"
require "./join_clause"
require "./query_record"
require "./dynamic_query"
require "./validations"
require "./create_operation"
require "./create_many_operation"

module Stitch
  # Expression => direction
  alias OrderBy = Hash(QueryExpression, String)

  abstract struct QueryBuilder(T)
    include Enumerable(T)
    include Iterable(T)
    include Validations

    macro table(name, as table_alias = nil)
      def sql_table_name
        {{name}}
      end

      def sql_table_alias
        {{table_alias || name}}
      end

      def model_relations : Array(String)
        [sql_table_alias]
      end
    end

    # Query multiple models at once. The first model in `T` is read from the table
    # called `name`, and each of the others from the join in the same position.
    #
    # ```
    # struct CommentWithPostQuery < Stitch::QueryBuilder({Comment, Post})
    #   from "comments", inner_join("posts", as: "p", on: "comments.post_id = p.id")
    # end
    # ```
    #
    # Joins that are only used for filtering need to go after the ones that
    # correspond to models.
    macro from(name, *joins)
      {% if T < Tuple && T.type_vars.size > joins.size + 1 %}
        {% raise "#{@type} returns #{T.type_vars.size} models, so `from` needs at least #{T.type_vars.size - 1} joins, but it has #{joins.size}" %}
      {% end %}

      def sql_table_name
        {{name}}
      end

      def sql_table_alias
        sql_table_name
      end

      def model_relations : Array(String)
        [
          {{name}},
          {% for join in joins %}
            {% as_arg = join.named_args && join.named_args.find { |arg| arg.name == "as".id } %}
            {{as_arg ? as_arg.value : (join.args[2] || join.args[0])}},
          {% end %}
        ]
      end

      def self.new
        super
          {% for join in joins %}
            .{{join}}
          {% end %}
      end
    end

    def self.[](transaction : ::DB::Transaction) : self
      new.with_transaction(transaction)
    end

    def self.[](transaction : Nil) : self
      new
    end

    def self.new(transaction_owner : ::Stitch::QueryBuilder)
      self[transaction_owner.transaction]
    end

    protected property? distinct : Bool = false
    protected property join_clause = [] of JoinClause
    protected property where_clause : QueryExpression?
    protected property order_by_clause : OrderBy?
    protected property limit_clause : Int32? = nil
    protected property offset_clause : Int32? = nil
    protected property transaction : Transaction? = nil

    def first
      first? || raise UnexpectedEmptyResultSet.new("#{self} returned no results")
    end

    def first(count : Int)
      limit count
    end

    def first?
      limit(1).each { |obj| return obj }
      nil
    end

    def each
      sql, args = render
      ResultSetIterator(T).new(
        db: connection(CONFIG.read_db),
        query: sql,
        args: args,
      )
    end

    def each(& : T ->)
      sql, args = render

      connection(Stitch::CONFIG.read_db).query_each sql, args: args do |rs|
        {% begin %}
          {% if T < Tuple %}
            yield({ {% for type, index in T.type_vars %} rs.read({{type}}) {% if index < T.type_vars.size - 1 %},{% end %} {% end %} })
          {% else %}
            yield T.new(rs)
          {% end %}
        {% end %}
      end
    end

    def merge(other : QueryBuilder) : self
      new = dup
      new.join_clause += other.join_clause
      if (my_where = new.where_clause) && (their_where = other.where_clause)
        new.where_clause = my_where & their_where
      else
        new.where_clause ||= other.where_clause
      end
      if (my_order = new.order_by_clause) && (their_order = other.order_by_clause)
        new.order_by_clause = my_order.merge(their_order)
      else
        new.order_by_clause ||= other.order_by_clause
      end
      new
    end

    def to_json(json : JSON::Builder) : Nil
      json.array do
        each(&.to_json(json))
      end
    end

    def to_sql : String
      render[0]
    end

    def |(other : self) : CompoundQuery
      CompoundQuery.new(self, "UNION", other, connection(CONFIG.read_db))
    end

    def &(other : self) : CompoundQuery
      CompoundQuery.new(self, "INTERSECT", other, connection(CONFIG.read_db))
    end

    def -(other : self) : CompoundQuery
      CompoundQuery.new(self, "EXCEPT", other, connection(CONFIG.read_db))
    end

    def count : Int64
      scalar "count(*)", as: Int64
    end

    # Use this query inside of another one. It includes all of this query's
    # clauses, but selects the given SQL expression instead of the model.
    #
    # ```
    # struct UserQuery < Stitch::QueryBuilder(User)
    #   table "users"
    #
    #   def members_of(group : Group)
    #     where id: MembershipQuery.new.for(group).subquery("user_id")
    #   end
    # end
    # ```
    def subquery(select expression : String) : Subquery
      args = [] of Value
      sql = String.build do |str|
        to_sql(str, args) { str << expression }
      end
      Subquery.new(sql, args)
    end

    # The SQL and bound values of a query to be used inside of another one. See
    # `QueryBuilder#subquery`.
    struct Subquery
      getter to_sql : String
      getter values : Array(Value)

      def initialize(@to_sql, @values)
      end
    end

    # :doc:
    protected def find(**params) : T?
      sql, args = where(**params).limit(1).render

      connection(CONFIG.read_db).query_one? sql, args: args, as: T
    end

    # :doc:
    protected def inner_join(other_table, on condition : String, as relation = nil)
      new = dup
      new.join_clause = join_clause.dup
      new.join_clause << JoinClause.new(other_table, relation, condition)
      new
    end

    # :doc:
    protected def left_join(other_table, on condition : String, as relation = nil)
      new = dup
      new.join_clause = join_clause.dup
      new.join_clause << JoinClause.new(other_table, relation, condition, join_type: "LEFT")
      new
    end

    # :doc:
    protected def where(**params : Value | Array | Subquery) : self
      where_clause = nil
      params.each do |key, value|
        column = QueryValue.new(key.to_s)
        case value
        when Array, Subquery
          new_clause = column.in?(value)
        else
          new_clause = column == value
        end

        if where_clause
          where_clause &= new_clause
        else
          where_clause = new_clause
        end
      end

      where_clause ? add_where(where_clause) : dup
    end

    # :doc:
    protected def where(table = sql_table_alias, &block : QueryRecord -> QueryExpression) : self
      add_where yield(QueryRecord.new(table))
    end

    # :doc:
    protected def where(lhs : String, comparator : String, rhs : String, values : Array = [] of Value) : self
      where "#{lhs} #{comparator} #{rhs}", values
    end

    # :doc:
    protected def where(expression : String, values : Array = [] of Value) : self
      add_where QueryExpression.parse(expression, values)
    end

    # :doc:
    # Match records for which the subquery returns any rows. This is mostly useful
    # when the subquery refers to this query's table.
    #
    # ```
    # struct GroupQuery < Stitch::QueryBuilder(Group)
    #   table "groups"
    #
    #   def with_members
    #     where_exists MembershipQuery.new
    #       .where("memberships.group_id = groups.id")
    #       .subquery("1")
    #   end
    # end
    # ```
    protected def where_exists(subquery : Subquery) : self
      add_where QueryExpression.new("EXISTS (#{subquery.to_sql})", subquery.values)
    end

    # :doc:
    # Match records whose columns are in the results of the given subqueries. This
    # is the same as passing them to `where`.
    protected def where_exists(**params : Subquery) : self
      where **params
    end

    private def add_where(expression : QueryExpression) : self
      if current_where_clause = @where_clause
        expression = current_where_clause & expression
      end

      new = dup
      new.where_clause = expression
      new
    end

    # :doc:
    protected def order_by(**params : OrderByDirection) : self
      order_by(**params.transform_values(&.to_s))
    end

    enum OrderByDirection
      ASC
      DESC
      ASC_NULLS_FIRST
      ASC_NULLS_LAST
      DESC_NULLS_FIRST
      DESC_NULLS_LAST

      def to_s
        {% for member in @type.constants %}
          if value == {{@type.constant(member)}}
            return {{member.stringify.tr("_", " ")}}
          end

          value.to_s
        {% end %}
      end
    end

    # :doc:
    protected def order_by(**params : String) : self
      order_by_clause = OrderBy.new(initial_capacity: params.size)
      params.each { |key, value| order_by_clause[QueryExpression.new(key.to_s)] = value }

      if current_order_clause = @order_by_clause
        order_by_clause = current_order_clause.merge(order_by_clause)
      end

      new = dup
      new.order_by_clause = order_by_clause
      new
    end

    # :doc:
    protected def order_by(expression : String, direction : String | OrderByDirection, args : Array = [] of Value) : self
      order_by_clause = OrderBy{QueryExpression.parse(expression, args) => direction.to_s}

      if current_order_clause = @order_by_clause
        order_by_clause = current_order_clause.merge(order_by_clause)
      end

      new = dup
      new.order_by_clause = order_by_clause
      new
    end

    # :doc:
    protected def limit(count : Int) : self
      new = dup
      new.limit_clause = count
      new
    end

    # :doc:
    protected def offset(count : Int) : self
      new = dup
      new.offset_clause = count
      new
    end

    # :doc:
    protected def distinct : self
      new = dup
      new.distinct = true
      new
    end

    protected def with_transaction(transaction : DB::Transaction) : self
      with_transaction Transaction.new(transaction)
    end

    protected def with_transaction(transaction : Transaction) : self
      new = dup
      new.transaction = transaction
      new
    end

    # :doc:
    protected def scalar(select expression : String, as type : U.class) : U forall U
      args = [] of Value
      sql = String.build do |str|
        to_sql str, args do
          expression.to_s str
        end
      end
      connection(CONFIG.read_db).query(sql, args: args) do |rs|
        raise DB::NoResultsError.new("no results") unless rs.move_next
        rs.read(U)
      end
    end

    def empty?
      none?
    end

    def any? : Bool
      !none?
    end

    def none? : Bool
      args = [] of Value
      sql = String.build do |str|
        str << "SELECT 1 AS one"
        str << " FROM " << sql_table_reference

        if join = join_clause
          join.each(&.to_sql(str))
        end

        if where = where_clause
          str << " WHERE "
          where.to_sql str, args
        end

        str << " LIMIT 1"
      end

      !connection(CONFIG.read_db).query_one? sql, args: args, as: Int32
    end

    # :doc:
    protected def insert(**values) : T
      insert values
    end

    # :doc:
    protected def insert(values : NamedTuple) : T
      insert values: values, on_conflict: nil
    end

    # :doc:
    protected def insert!(**values) : Bool
      insert! values
    end

    # :doc:
    protected def insert!(values : NamedTuple) : Bool
      insert! values: values, on_conflict: nil
    end

    # :doc:
    protected def insert(values : NamedTuple, on_conflict : ConflictHandler?) : T
      create_operation.call(self, values, on_conflict: on_conflict)
    end

    # :doc:
    protected def insert!(values : NamedTuple, on_conflict : ConflictHandler?) : Bool
      create_operation.call!(self, values, on_conflict: on_conflict)
    end

    # :doc:
    # Insert multiple records, returning them. If `on_conflict` skips any of the
    # records, those aren't included.
    protected def insert(records : Array(NamedTuple), on_conflict : ConflictHandler? = nil) : Array(T)
      create_many_operation.call(self, records, on_conflict: on_conflict)
    end

    # Insert multiple records, returning how many rows were inserted or updated.
    protected def insert!(records : Array(NamedTuple), on_conflict : ConflictHandler? = nil) : Int32
      create_many_operation.call!(self, records, on_conflict: on_conflict)
    end

    private def create_operation
      CreateOperation(T).new(connection(CONFIG.write_db))
    end

    private def create_many_operation
      CreateManyOperation(T).new(connection(CONFIG.write_db))
    end

    # :doc:
    protected def update(**params) : Array(T)
      update params
    end

    # :doc:
    protected def update(*expressions) : Array(T)
      UpdateOperation(T).new(connection(CONFIG.write_db))
        .call self,
          set: expressions.join(", "),
          where: @where_clause
    end

    # :doc:
    protected def update(set clause : String, args : Array)
      UpdateOperation(T).new(connection(CONFIG.write_db))
        .call self,
          set: clause,
          args: args,
          where: @where_clause
    end

    # :doc:
    protected def update(params : NamedTuple) : Array(T)
      UpdateOperation(T).new(connection(CONFIG.write_db))
        .call self,
          set: params,
          where: @where_clause
    end

    # :doc:
    # Update all matching records, returning how many were updated. Use this
    # instead of `update` when you don't need the updated records, since it avoids
    # loading them all into memory.
    protected def update!(**params) : Int64
      update! params
    end

    # :doc:
    # :ditto:
    protected def update!(*expressions) : Int64
      UpdateOperation(T).new(connection(CONFIG.write_db))
        .call! self,
          set: expressions.join(", "),
          where: @where_clause
    end

    # :doc:
    # :ditto:
    protected def update!(set clause : String, args : Array) : Int64
      UpdateOperation(T).new(connection(CONFIG.write_db))
        .call! self,
          set: clause,
          args: args,
          where: @where_clause
    end

    # :doc:
    # :ditto:
    protected def update!(params : NamedTuple) : Int64
      UpdateOperation(T).new(connection(CONFIG.write_db))
        .call! self,
          set: params,
          where: @where_clause
    end

    # :doc:
    protected def delete
      DeleteOperation.new(connection(CONFIG.write_db))
        .call sql_table_reference,
          where: @where_clause
    end

    protected def write_db
      connection(CONFIG.write_db)
    end

    protected def read_db
      connection(CONFIG.read_db)
    end

    # :doc:
    #
    # Runs the block in a transaction. If this query is already in one, the block
    # runs in a savepoint inside it. If the block raises, only its own changes are
    # rolled back, unless the exception also reaches the outer transaction.
    protected def transaction(&)
      old_txn = @transaction
      if old_txn && !old_txn.closed?
        old_txn.savepoint do |txn|
          @transaction = txn
          yield txn
        ensure
          @transaction = old_txn
        end
      else
        Stitch.transaction do |txn|
          @transaction = txn
          yield txn
        ensure
          @transaction = old_txn
        end
      end
    end

    protected def sql_table_reference : String
      if sql_table_name == sql_table_alias
        sql_table_name
      else
        "#{sql_table_name} AS #{sql_table_alias}"
      end
    end

    # SQLite does this weird thing where it allows you to use the table alias in
    # some places but `RETURNING` requires the table's government name.
    protected def returning_columns(io : IO) : Nil
      if sql_table_name == sql_table_alias
        select_columns io
      else
        select_columns io, sql_table_name
      end
    end

    # :doc:
    protected def select_columns
      String.build { |str| select_columns str }
    end

    # :doc:
    protected def select_columns(relation_name : String?)
      String.build { |str| select_columns str, relation_name }
    end

    # Columns are qualified with `relation_name` or, if that's `nil`, with the
    # relation each model is read from.
    protected def select_columns(io : IO, relation_name : String? = nil) : Nil
      {% if T < Tuple %}
        {% for type, index in T.type_vars %}
          select_columns_for_model {{type}}, io, relation_name || model_relations[{{index}}]
          {% if index < T.type_vars.size - 1 %}
            io << ", "
          {% end %}
        {% end %}
      {% else %}
        select_columns_for_model T, io, relation_name || model_relations[0]
      {% end %}
    end

    protected def select_columns_for_model(model : U.class, io : IO, relation_name : String) : Nil forall U
      {% begin %}
        {%
          ivars = U.instance_vars.reject do |ivar|
            ann = ivar.annotation(::Stitch::Field) || ivar.annotation(::DB::Field)
            ann && ann[:ignore]
          end
        %}

        {% for ivar, index in ivars %}
          {% ann = ivar.annotation(::Stitch::Field) || ivar.annotation(::DB::Field) %}

          {% if ann && (key = ann[:key]) %}
            relation_name.inspect io
            io << ".{{key.id}}"
          {% elsif ann && ann[:select] %}
            {{ann[:select]}}.to_s io
            io << " AS {{(ann[:as] || ivar).id}}"
          {% else %}
            relation_name.inspect io
            io << %{."{{ivar.name}}"}
          {% end %}

          {% if index < ivars.size - 1 %}
            io << ", "
          {% end %}
        {% end %}
      {% end %}
    end

    # The SQL for this query and the values to bind to its placeholders
    protected def render : {String, Array(Value)}
      args = [] of Value
      sql = String.build do |str|
        to_sql str, args
      end
      {sql, args}
    end

    # :doc:
    protected def to_sql(io, args : Array(Value)) : Nil
      to_sql(io, args) { select_columns io }
    end

    private def to_sql(str, args : Array(Value), &) : Nil
      str << "SELECT "
      if distinct?
        str << "DISTINCT "
      end

      # SELECT columns
      yield str

      str << " FROM " << sql_table_reference

      @join_clause.each do |join|
        join.to_sql str
      end

      if where = @where_clause
        str << " WHERE "
        where.to_sql str, args
      end

      if order = @order_by_clause
        str << " ORDER BY "
        order.each_with_index(1) do |(expression, direction), index|
          expression.to_sql str, args
          str << ' ' << direction.upcase
          if index < order.size
            str << ", "
          end
        end
      end

      if limit = @limit_clause
        str << " LIMIT ?"
        args << limit
      elsif @offset_clause
        # SQLite only allows OFFSET after a LIMIT. A negative one means no limit.
        str << " LIMIT -1"
      end

      if offset = @offset_clause
        str << " OFFSET ?"
        args << offset
      end
    end

    # Write the SQL for this query as one side of a set operation. SQLite doesn't
    # allow either side to have its own ORDER BY, LIMIT, or OFFSET unless it's
    # inside of a subquery.
    protected def to_operand_sql(io, args : Array(Value), *, first : Bool) : Nil
      unless @order_by_clause || @limit_clause || @offset_clause
        return to_sql(io, args)
      end

      {% if T < Tuple %}
        # When models have column names in common, `SELECT *` from a subquery
        # renames the duplicates (`id` becomes `id:1`), but we need the original
        # names to populate the models. Set operations get their column names from
        # the first SELECT, so we start with one that has the right names and no
        # rows. The GROUP BY keeps aggregate functions from returning a row.
        if first
          io << "SELECT "
          select_columns io
          io << " FROM " << sql_table_reference
          @join_clause.each(&.to_sql(io))
          io << " WHERE 0 GROUP BY NULL UNION ALL "
        end
      {% end %}

      io << "SELECT * FROM ("
      to_sql io, args
      io << ')'
    end

    private def connection(db)
      @transaction.try(&.connection) || db
    end

    class ResultSetIterator(T)
      include Iterator(T)

      @result_set : DB::ResultSet

      def initialize(db : DB::Database | DB::Connection, query : String, @args : Array(Value))
        @result_set = db.query(query, args: @args)
      end

      def next
        if @result_set.move_next
          {% if T < Tuple %}
            {
              {% for type in T.type_vars %}
                @result_set.read({{type}}),
              {% end %}
            }
          {% else %}
            T.new(@result_set)
          {% end %}
        else
          @result_set.close
          stop
        end
      end

      def finalize
        @result_set.close
      end
    end

    struct CompoundQuery(T)
      include Enumerable(T)

      protected property limit : Int64? = nil

      def initialize(
        @lhs : QueryBuilder(T),
        @combinator : String,
        @rhs : QueryBuilder(T),
        @connection : ::DB::Database | ::DB::Connection,
      )
      end

      def each(& : T ->)
        sql, args = render

        @connection.query_each sql, args: args do |rs|
          {% if T < Tuple %}
            yield({ {% for type, index in T.type_vars %} rs.read({{type}}) {% if index < T.type_vars.size - 1 %},{% end %} {% end %} })
          {% else %}
            yield T.new(rs)
          {% end %}
        end
      end

      def first(count : Int)
        new = dup
        new.limit = count
        new
      end

      def to_sql
        render[0]
      end

      private def render : {String, Array(Value)}
        args = [] of Value
        sql = String.build do |str|
          @lhs.to_operand_sql str, args, first: true
          str << ' ' << @combinator << ' '
          @rhs.to_operand_sql str, args, first: false
          if limit = @limit
            str << " LIMIT ?"
            args << limit
          end
        end
        {sql, args}
      end
    end
  end
end

struct NamedTuple
  def transform_values(&)
    {% begin %}
      {
        {% for key, value in T %}
          {{key.stringify}}: yield(self[:{{key.stringify}}]),
        {% end %}
      }
    {% end %}
  end
end
