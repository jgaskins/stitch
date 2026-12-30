require "db"

module Stitch
  # The transaction yielded by `Stitch.transaction`. It works like any other
  # `DB::Transaction`, but can also run blocks after it commits or rolls back.
  #
  # ```
  # Stitch.transaction do |txn|
  #   user = UserQuery[txn].create(name: "Jamie")
  #   txn.after_commit { SendWelcomeEmail.enqueue(user.id) }
  # end
  # ```
  #
  # Hooks run in the order they were added, when the outermost
  # `Stitch.transaction` block ends and its connection is back in the pool. This
  # makes it safe to query the database or start another transaction from them.
  # They can't change the outcome of the transaction, so if a hook raises, the
  # rest still run and then `Stitch.transaction` raises the hook's exception. If
  # the block itself raised, that exception is raised and the hook's is logged.
  class Transaction < DB::Transaction
    # :nodoc:
    alias Hook = Proc(Nil)

    # :nodoc:
    getter? committed = false
    protected getter after_commit_hooks = [] of Hook
    protected getter after_rollback_hooks = [] of Hook
    @nested : Transaction?

    # :nodoc:
    def initialize(@original : DB::Transaction, @parent : Transaction? = nil, *, @run_hooks : Bool = false)
    end

    # Run the block once the changes made in this transaction are permanent. In a
    # nested transaction, that's when the outermost one commits.
    def after_commit(&block : ->) : Nil
      ensure_hooks_allowed!
      @after_commit_hooks << block
    end

    # Run the block if the changes made in this transaction are rolled back. In a
    # nested transaction, this includes when an outer one is rolled back.
    def after_rollback(&block : ->) : Nil
      ensure_hooks_allowed!
      @after_rollback_hooks << block
    end

    def connection : DB::Connection
      @original.connection
    end

    def commit
      ensure_open!
      begin
        @original.commit
      rescue ex
        rollback if @parent
        raise ex
      end
      @committed = true
      # If this is a nested transaction, its fate now depends on the parent's
      @parent.try &.add_hooks(
        after_commit: @after_commit_hooks,
        after_rollback: @after_rollback_hooks,
      )
      super
    end

    def rollback
      ensure_open!
      begin
        @original.rollback
      rescue ex
        raise ex unless @parent
        # Some errors make SQLite roll back the entire transaction by itself, so
        # this savepoint is already gone
        CONFIG.log.debug(exception: ex) { "Could not roll back savepoint" }
      end
      # If this is a nested transaction, it's rolled back whatever the parent does
      @parent.try &.add_hooks(
        after_commit: @after_rollback_hooks,
        after_rollback: @after_rollback_hooks,
      )
      super
    end

    def begin_transaction : DB::Transaction
      @nested = Transaction.new(@original.begin_transaction, parent: self, run_hooks: @run_hooks)
    end

    # Yields a nested transaction, which can be rolled back without rolling back
    # this one.
    def transaction(& : Transaction -> T) : T? forall T
      super { |txn| yield txn.as(Transaction) }
    end

    # :nodoc:
    #
    # Like `#transaction`, but it can be used while there is already a nested
    # transaction, and always returns the result of the block. Like
    # `Stitch.transaction`, it raises if the block raised `DB::Rollback`.
    def savepoint(& : Transaction -> T) forall T
      result = uninitialized T
      completed = false
      innermost.transaction do |txn|
        result = yield txn
        completed = true
      end

      if completed
        result
      else
        raise "Transaction block is incomplete - unexpected rollback?"
      end
    end

    # Savepoints are a stack, so a new one always goes inside the latest open one
    protected def innermost : Transaction
      if (nested = @nested) && !nested.closed?
        nested.innermost
      else
        self
      end
    end

    # :nodoc:
    def release_from_nested_transaction
      @original.release_from_nested_transaction
    end

    # :nodoc:
    #
    # `DB::SavePointTransaction` calls this on its parent
    def create_save_point_transaction(parent : DB::Transaction) : DB::SavePointTransaction
      @original.create_save_point_transaction(parent)
    end

    protected def do_close
      @original.close
    end

    protected def add_hooks(*, after_commit : Array(Hook), after_rollback : Array(Hook)) : Nil
      @after_commit_hooks.concat after_commit
      @after_rollback_hooks.concat after_rollback
    end

    # :nodoc:
    #
    # Each hook only runs once, even if this is called again. `error` is the
    # exception already being raised, if any, which takes precedence over any
    # raised by the hooks.
    def run_hooks(error : ::Exception? = nil) : Nil
      hook_error = nil
      hooks = committed? ? @after_commit_hooks : @after_rollback_hooks
      while hook = hooks.shift?
        begin
          hook.call
        rescue ex
          if error || hook_error
            CONFIG.log.error(exception: ex) { "Error in transaction hook" }
          else
            hook_error = ex
          end
        end
      end

      raise hook_error if hook_error
    end

    private def ensure_open! : Nil
      raise DB::Error.new("Transaction already closed") if closed?
    end

    private def ensure_hooks_allowed! : Nil
      ensure_open!
      unless @run_hooks
        raise Error.new("Transaction hooks only work with transactions started by Stitch.transaction")
      end
    end
  end
end
