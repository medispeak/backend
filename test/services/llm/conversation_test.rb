require "test_helper"

module Llm
  class ConversationTest < ActiveSupport::TestCase
    test "the results of calls made at once follow them, whatever was said in between" do
      turns = Conversation.new([
        said("user", "Pulse 84 and temperature 99"),
        call("a"), call("b"), output("a"), said("system", "The page changed."), output("b"),
        said("user", "Save it")
      ]).turns

      assert_equal %w[user assistant system user], turns.map(&:role)
      assert_equal %w[a b], turns.second.calls.pluck(:id)
      assert_equal [ { id: "a", output: "Done a" }, { id: "b", output: "Done b" } ], turns.second.results
    end

    test "what the model said and called at once is one turn, and the next calls are another" do
      turns = Conversation.new([
        said("user", "Open vitals"), said("assistant", "One moment."), call("a"), output("a"), call("b"), output("b")
      ]).turns

      assert_equal [ "Open vitals", "One moment.", "" ], turns.map(&:text)
      assert_equal [ [], %w[a], %w[b] ], turns.map { |turn| turn.calls.pluck(:id) }
    end

    test "a call that was cut off still gets a result" do
      turn = Conversation.new([ call("a"), said("user", "Stop") ]).turns.first
      assert_equal [ { id: "a", output: "No result." } ], turn.results
    end

    test "only complete items of a known kind are valid" do
      assert Conversation.new([ said("user", "Hi"), call("a"), output("a") ]).valid?
      [
        nil, "text", [], [ "text" ], [ { "type" => "mcp_call" } ], [ said("developer", "Hi") ],
        [ call("a").except("arguments") ], [ output("a").merge("output" => { "a" => 1 }) ],
        [ { "type" => "message", "role" => "user", "content" => "Hi" } ]
      ].each { |items| assert_not Conversation.new(items).valid?, "expected #{items.inspect} to be refused" }
    end

    private

    def said(role, text)
      { "type" => "message", "role" => role, "content" => [ { "type" => "input_text", "text" => text } ] }
    end

    def call(id)
      { "type" => "function_call", "call_id" => id, "name" => "press", "arguments" => "{}" }
    end

    def output(id)
      { "type" => "function_call_output", "call_id" => id, "output" => "Done #{id}" }
    end
  end
end
