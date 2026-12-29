require "./spec_helper"

private struct CommentWithPostQuery < Stitch::QueryBuilder({Comment, Post})
  from "comments", inner_join("posts", as: "p", on: "comments.post_id = p.id")

  def by_author(author : String)
    where(author: author)
  end

  def on_post_titled(title : String)
    where("p.title": title)
  end

  def by_author_block(author : String)
    where { |comment| comment.author == author }
  end

  def ordered
    order_by("comments.id": "ASC")
  end
end

private struct UnaliasedJoinQuery < Stitch::QueryBuilder({Comment, Post})
  from "comments", inner_join("posts", on: "comments.post_id = posts.id")
end

private struct PositionalJoinQuery < Stitch::QueryBuilder({Comment, Post})
  from "comments", inner_join("posts", "comments.post_id = p.id", "p")
end

# Pairs each comment with the next one on the same post
private struct ConsecutiveCommentQuery < Stitch::QueryBuilder({Comment, Comment, Post})
  from "comments",
    inner_join("comments", as: "next", on: "next.id = comments.id + 1 AND next.post_id = comments.post_id"),
    inner_join("posts", as: "p", on: "comments.post_id = p.id")
end

private struct CommentedPostQuery < Stitch::QueryBuilder(Post)
  from "posts", inner_join("comments", as: "c", on: "c.post_id = posts.id")
end

describe "Stitch::QueryBuilder.from" do
  before_each { clear_tables }

  it "returns a tuple of models for each row" do
    post = PostQuery.new.create("Post", "post body")
    comment = CommentQuery.new.create(post.id, "comment body", "Alice")

    CommentWithPostQuery.new.to_a.should eq [{comment, post}]
    CommentWithPostQuery.new.first.should eq({comment, post})
    CommentWithPostQuery.new.each.to_a.should eq [{comment, post}]
  end

  it "composes with other query methods" do
    a = PostQuery.new.create("a", "body")
    b = PostQuery.new.create("b", "body")
    on_a = CommentQuery.new.create(a.id, "1", "Alice")
    on_b = CommentQuery.new.create(b.id, "2", "Bob")
    query = CommentWithPostQuery.new

    query.by_author("Alice").to_a.should eq [{on_a, a}]
    query.by_author_block("Bob").to_a.should eq [{on_b, b}]
    query.on_post_titled("b").to_a.should eq [{on_b, b}]
    query.ordered.first(1).to_a.should eq [{on_a, a}]
    query.count.should eq 2
    query.on_post_titled("a").any?.should be_true
    query.on_post_titled("c").any?.should be_false
    (query.by_author("Alice") | query.by_author("Bob")).to_a.should eq [{on_a, a}, {on_b, b}]
  end

  it "can be used in a transaction" do
    Stitch.transaction do |txn|
      post = PostQuery[txn].create("Post", "body")
      comment = CommentQuery[txn].create(post.id, "body", "Alice")

      CommentWithPostQuery[txn].to_a.should eq [{comment, post}]
    end
  end

  it "supports joins without an alias" do
    post = PostQuery.new.create("Post", "body")
    comment = CommentQuery.new.create(post.id, "body", "Alice")

    UnaliasedJoinQuery.new.to_a.should eq [{comment, post}]
  end

  it "supports joins with positional arguments" do
    post = PostQuery.new.create("Post", "body")
    comment = CommentQuery.new.create(post.id, "body", "Alice")

    PositionalJoinQuery.new.to_a.should eq [{comment, post}]
  end

  it "supports returning the same model from different relations" do
    post = PostQuery.new.create("Post", "body")
    first = CommentQuery.new.create(post.id, "1", "Alice")
    second = CommentQuery.new.create(post.id, "2", "Bob")

    ConsecutiveCommentQuery.new.to_a.should eq [{first, second, post}]
  end

  it "supports returning a single model" do
    post = PostQuery.new.create("a", "body")
    PostQuery.new.create("b", "body")
    CommentQuery.new.create(post.id, "body", "Alice")

    CommentedPostQuery.new.to_a.should eq [post]
  end
end
