module Llm
  # A conversation in which the model calls functions, as the items a client
  # keeps of it (the shape of OpenAI's Responses API). Chat APIs are
  # stricter: the results of a group of calls must follow it at once, even if
  # something else was said while they were being carried out.
  class Conversation
    # calls: [{ id:, name:, arguments: }], results: [{ id:, output: }].
    Turn = Struct.new(:role, :text, :calls, :results, keyword_init: true)

    ROLES = %w[user system assistant].freeze
    # A call that was cut off. Every call needs a result.
    NO_RESULT = "No result.".freeze

    def initialize(items)
      @items = items
    end

    def valid?
      @items.is_a?(Array) && @items.any? && @items.all? { |item| item.is_a?(Hash) && item?(item) }
    end

    def turns
      @items
        .slice_when { |before, after| !(assistant?(before) && call?(after)) }
        .reject { |group| output?(group.first) }
        .map { |group| turn(group) }
    end

    private

    def item?(item)
      case item["type"]
      when "message" then ROLES.include?(item["role"]) && item["content"].is_a?(Array)
      when "function_call" then strings?(item, "call_id", "name", "arguments")
      when "function_call_output" then strings?(item, "call_id", "output")
      end
    end

    def strings?(item, *keys)
      item.values_at(*keys).all?(String)
    end

    def output?(item)
      item["type"] == "function_call_output"
    end

    def call?(item)
      item["type"] == "function_call"
    end

    def assistant?(item)
      call?(item) || item["role"] == "assistant"
    end

    # One message, or what the model said and called at once.
    def turn(group)
      calls, messages = group.partition { |item| call?(item) }
      Turn.new(
        role: calls.any? ? "assistant" : messages.first["role"],
        text: messages.map { |message| text_of(message) }.join("\n"),
        calls: calls.map { |call| { id: call["call_id"], name: call["name"], arguments: call["arguments"] } },
        results: calls.map { |call| { id: call["call_id"], output: outputs.fetch(call["call_id"], NO_RESULT) } }
      )
    end

    def text_of(message)
      message["content"].filter_map { |part| part["text"] if part.is_a?(Hash) }.join("\n")
    end

    def outputs
      @outputs ||= @items.select { |item| output?(item) }.to_h { |item| item.values_at("call_id", "output") }
    end
  end
end
