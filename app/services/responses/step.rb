module Responses
  # Asks the account's structuring model what to do next: which of the client's
  # functions to call, or what to say. The client carries that out and comes back
  # with the results, until nothing is left to do.
  class Step < Request
    MAX_ITEMS = 500
    MAX_ITEMS_BYTES = 400_000

    private

    def function
      :structuring
    end

    def configured?
      config.capability?(:supports_function_calling)
    end

    def problem
      return brief.error if brief.error
      return if conversation.valid? && items.size <= MAX_ITEMS && items.to_json.bytesize <= MAX_ITEMS_BYTES

      "items must be messages, function calls and their outputs, at most #{MAX_ITEMS}"
    end

    def perform
      Llm::Caller.converse(config, instructions: brief.instructions, conversation: conversation, tools: brief.functions)
    end

    # In the shape of the items, so the client can add it to them as it is.
    def serialize(result)
      text = result.text.to_s.strip
      message = { type: "message", role: "assistant", content: [ { type: "output_text", text: text } ] }
      { output: [ (message if text.present?), *result.tool_calls ].compact }
    end

    def brief
      @brief ||= Brief.new(@params)
    end

    def items
      @params["items"]
    end

    def conversation
      @conversation ||= Llm::Conversation.new(items)
    end
  end
end
