require "./spec_helper"
require "log/spec"

private struct HookedPostQuery < Stitch::QueryBuilder(Post)
  table "posts"

  def create_with_hook(title : String, &block : ->) : Post
    transaction.try &.after_commit(&block)
    insert title: title, body: "body"
  end

  def create_pair(events = [] of String) : Array(Post)
    transaction do |txn|
      txn.after_commit { events << "commit" }
      [
        insert(title: "One", body: "body"),
        insert(title: "Two", body: "body"),
      ]
    end
  end

  def create_with_comment(comments : HookedCommentQuery) : Post
    transaction do
      post = insert(title: "Commented", body: "body")
      comments.create_in_transaction(post)
      post
    end
  end

  def create_and_roll_back
    transaction do
      insert title: "Failed", body: "body"
      raise DB::Rollback.new
    end
  end

  def create_and_fail
    transaction do
      insert title: "Failed", body: "body"
      raise "oops"
    end
  end
end

private struct HookedCommentQuery < Stitch::QueryBuilder(Comment)
  table "comments"

  def create_in_transaction(post : Post) : Comment
    transaction { insert post_id: post.id, body: "body", author: "Alice" }
  end
end

private def commit_with_return(events)
  Stitch.transaction do |txn|
    txn.after_commit { events << "commit" }
    PostQuery[txn].create("Returned", "body")
    return "returned"
  end
end

describe Stitch::Transaction do
  before_each { clear_tables }

  it "returns the result of the block" do
    Stitch.transaction { |txn| PostQuery[txn].create("Post", "body") }.title.should eq "Post"
  end

  it "runs only after_commit hooks, in order, when it commits" do
    events = [] of String

    Stitch.transaction do |txn|
      txn.after_commit { events << "first" }
      txn.after_rollback { events << "rollback" }
      txn.after_commit { events << "second" }
      events << "block"
    end

    events.should eq %w[block first second]
  end

  it "runs only after_rollback hooks when the block raises" do
    events = [] of String

    expect_raises Exception, "oops" do
      Stitch.transaction do |txn|
        txn.after_commit { events << "commit" }
        txn.after_rollback { events << "rollback" }
        PostQuery[txn].create("Post", "body")
        raise "oops"
      end
    end

    events.should eq %w[rollback]
    PostQuery.new.record_count.should eq 0
  end

  it "waits until the block ends when committed explicitly" do
    events = [] of String

    expect_raises Exception, "too late" do
      Stitch.transaction do |txn|
        txn.after_commit { events << "commit" }
        txn.after_rollback { events << "rollback" }
        PostQuery[txn].create("Post", "body")
        txn.commit
        events << "block"
        raise "too late"
      end
    end

    events.should eq %w[block commit]
    PostQuery.new.record_count.should eq 1
  end

  it "runs after_rollback hooks when rolled back explicitly" do
    events = [] of String

    Stitch.transaction do |txn|
      txn.after_commit { events << "commit" }
      txn.after_rollback { events << "rollback" }
      txn.rollback
    end

    events.should eq %w[rollback]
  end

  it "commits and runs hooks when the block returns from the method" do
    events = [] of String

    commit_with_return(events).should eq "returned"

    events.should eq %w[commit]
    PostQuery.new.record_count.should eq 1
  end

  it "lets hooks query the database and start transactions" do
    count = nil

    # The in-memory database only exists on one connection, so this also makes
    # sure it was returned to the pool
    Stitch.transaction do |txn|
      PostQuery[txn].create("First", "body")
      txn.after_commit do
        Stitch.transaction { |other| PostQuery[other].create("Second", "body") }
        count = PostQuery.new.record_count
      end
    end

    count.should eq 2
  end

  it "rolls back when it can't commit" do
    events = [] of String
    TEST_DB.exec "CREATE TABLE deferred_children (parent_id INTEGER REFERENCES posts(id) DEFERRABLE INITIALLY DEFERRED)"
    TEST_DB.exec "PRAGMA foreign_keys = ON"

    begin
      expect_raises SQLite3::Exception, /FOREIGN KEY/ do
        Stitch.transaction do |txn|
          txn.after_commit { events << "commit" }
          txn.after_rollback { events << "rollback" }
          txn.connection.exec "INSERT INTO deferred_children VALUES (-1)"
        end
      end

      events.should eq %w[rollback]
      TEST_DB.scalar("SELECT count(*) FROM deferred_children").should eq 0
      # The connection is still usable
      Stitch.transaction { |txn| PostQuery[txn].create("Post", "body") }
    ensure
      TEST_DB.exec "PRAGMA foreign_keys = OFF"
      TEST_DB.exec "DROP TABLE deferred_children"
    end
  end

  it "raises the original error when SQLite has already rolled back" do
    rolled_back = false
    TagQuery.new.create("taken")

    expect_raises SQLite3::Exception, /UNIQUE/ do
      Stitch.transaction do |txn|
        txn.after_rollback { rolled_back = true }
        txn.connection.exec "INSERT OR ROLLBACK INTO tags (name) VALUES ('taken')"
      end
    end

    rolled_back.should be_true
    Stitch.transaction { |txn| PostQuery[txn].create("Post", "body") }
  end

  describe "when a hook raises" do
    it "stays committed, runs the other hooks and raises the hook's error" do
      events = [] of String

      expect_raises Exception, "hook failed" do
        Stitch.transaction do |txn|
          PostQuery[txn].create("Post", "body")
          txn.after_commit { raise "hook failed" }
          txn.after_commit { events << "commit" }
          txn.after_rollback { events << "rollback" }
        end
      end

      events.should eq %w[commit]
      PostQuery.new.record_count.should eq 1
    end

    it "raises the error from the block and logs the hook's" do
      Log.capture "stitch" do |logs|
        expect_raises Exception, "oops" do
          Stitch.transaction do |txn|
            txn.after_rollback { raise "hook failed" }
            raise "oops"
          end
        end

        logs.check :error, /transaction hook/
        logs.entry.exception.try(&.message).should eq "hook failed"
      end
    end
  end

  describe "nested transactions" do
    it "waits for the outer transaction to commit" do
      events = [] of String

      Stitch.transaction do |outer|
        outer.transaction do |inner|
          inner.after_commit { events << "inner commit" }
          inner.after_rollback { events << "inner rollback" }
          PostQuery[inner].create("Inner", "body")
        end
        events << "outer block"
      end

      events.should eq ["outer block", "inner commit"]
      PostQuery.new.record_count.should eq 1
    end

    it "is rolled back along with the outer transaction" do
      events = [] of String

      expect_raises Exception, "oops" do
        Stitch.transaction do |outer|
          outer.transaction do |inner|
            inner.after_commit { events << "inner commit" }
            inner.after_rollback { events << "inner rollback" }
          end
          raise "oops"
        end
      end

      events.should eq ["inner rollback"]
    end

    it "can roll back without rolling back the outer transaction" do
      events = [] of String

      Stitch.transaction do |outer|
        outer.after_commit { events << "outer commit" }
        PostQuery[outer].create("Outer", "body")
        outer.transaction do |inner|
          inner.after_commit { events << "inner commit" }
          inner.after_rollback { events << "inner rollback" }
          PostQuery[inner].create("Inner", "body")
          raise DB::Rollback.new
        end
      end

      events.should eq ["outer commit", "inner rollback"]
      PostQuery.new.map(&.title).should eq ["Outer"]
    end
  end

  it "keeps the original error and hooks when SQLite rolls back a nested transaction by itself" do
    events = [] of String
    TagQuery.new.create("taken")

    expect_raises SQLite3::Exception, /UNIQUE/ do
      Stitch.transaction do |outer|
        outer.after_rollback { events << "outer" }
        outer.transaction do |inner|
          inner.after_rollback { events << "inner" }
          inner.connection.exec "INSERT OR ROLLBACK INTO tags (name) VALUES ('taken')"
        end
      end
    end

    events.should eq %w[outer inner]
    Stitch.transaction { |txn| PostQuery[txn].create("Post", "body") }
  end

  it "raises if SQLite already rolled back a nested transaction that tries to commit" do
    events = [] of String
    TagQuery.new.create("taken")

    expect_raises SQLite3::Exception, /no such savepoint/ do
      Stitch.transaction do |outer|
        outer.transaction do |inner|
          inner.after_commit { events << "commit" }
          inner.after_rollback { events << "rollback" }
          begin
            inner.connection.exec "INSERT OR ROLLBACK INTO tags (name) VALUES ('taken')"
          rescue SQLite3::Exception
          end
        end
      end
    end

    events.should eq %w[rollback]
  end

  it "can't add hooks or be closed again after it's closed" do
    Stitch.transaction do |txn|
      txn.commit
      expect_raises(DB::Error, /closed/) { txn.after_commit { } }
      expect_raises(DB::Error, /closed/) { txn.rollback }
    end
  end

  it "can add hooks from inside a query" do
    events = [] of String

    Stitch.transaction do |txn|
      HookedPostQuery[txn].create_with_hook("Post") { events << "commit" }
      events << "block"
    end

    events.should eq %w[block commit]
  end

  describe "QueryBuilder#transaction with a block" do
    it "starts a transaction if the query isn't in one" do
      events = [] of String

      HookedPostQuery.new.create_pair(events).map(&.title).should eq %w[One Two]
      expect_raises(Exception, "oops") { HookedPostQuery.new.create_and_fail }

      events.should eq %w[commit]
      PostQuery.new.map(&.title).should eq %w[One Two]
    end

    it "uses a savepoint if the query is in a transaction" do
      events = [] of String

      Stitch.transaction do |txn|
        PostQuery[txn].create("Outer", "body")
        HookedPostQuery[txn].create_pair(events).map(&.title).should eq %w[One Two]
        events << "block"
        txn.closed?.should be_false
      end

      events.should eq %w[block commit]
      PostQuery.new.map(&.title).should eq %w[Outer One Two]
    end

    it "is rolled back along with the query's transaction" do
      expect_raises Exception, "too late" do
        Stitch.transaction do |txn|
          HookedPostQuery[txn].create_pair
          raise "too late"
        end
      end

      PostQuery.new.record_count.should eq 0
    end

    it "rolls back only the block if its exception is rescued" do
      events = [] of String

      Stitch.transaction do |txn|
        query = HookedPostQuery[txn]
        PostQuery[txn].create("Before", "body")
        expect_raises(Exception, "oops") { query.create_and_fail }
        expect_raises(Exception, /incomplete/) { query.create_and_roll_back }
        # The query can still be used in the outer transaction
        query.create_pair(events)
      end

      events.should eq %w[commit]
      PostQuery.new.map(&.title).should eq %w[Before One Two]
    end

    it "can be used inside another query's block in the same transaction" do
      Stitch.transaction do |txn|
        HookedPostQuery[txn].create_with_comment(HookedCommentQuery[txn])
      end

      PostQuery.new.map(&.title).should eq %w[Commented]
      CommentQuery.new.map(&.author).should eq %w[Alice]
    end

    it "rolls back the query's transaction if the exception isn't rescued" do
      expect_raises Exception, "oops" do
        Stitch.transaction do |txn|
          PostQuery[txn].create("Outer", "body")
          HookedPostQuery[txn].create_and_fail
        end
      end

      PostQuery.new.record_count.should eq 0
    end

    it "starts a transaction if the query's has already finished" do
      Stitch.transaction do |txn|
        query = HookedPostQuery[txn]
        txn.after_commit do
          expect_raises(Exception, "oops") { query.create_and_fail }
        end
      end

      PostQuery.new.record_count.should eq 0
    end
  end

  it "still accepts other DB transactions in queries, but without hooks" do
    TEST_DB.transaction do |txn|
      PostQuery[txn].create("Post", "body")

      expect_raises Stitch::Error, /Stitch\.transaction/ do
        HookedPostQuery[txn].create_with_hook("Other") { }
      end
    end

    PostQuery.new.map(&.title).should eq ["Post"]
  end
end
