module Responses
  # Asks the account's structuring model what to do next: which of the client's
  # functions to call, or what to say. The client carries that out and comes back
  # with the results, until nothing is left to do.
  class Step < Request
    MAX_ITEMS = 500
    MAX_ITEMS_BYTES = 400_000
    MAX_SUMMARY_LENGTH = 10_000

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

    # The calls that came before are in it again: the client may have made some
    # without asking, and only it knows what came of them. Neither the outputs
    # nor the other messages are kept, because they show what is on the screen,
    # nor words that come with a call, which were chosen before its result.
    def keep(result)
      calls = [ *items, *result.tool_calls ].map(&:with_indifferent_access).select { |item| item[:type] == "function_call" }
      steps = calls.index_by { |call| call[:call_id] }.map do |id, call|
        { call_id: id, name: call[:name], arguments: call[:arguments], text: summaries[id] }
      end
      text = result.text.to_s.strip
      steps << { call_id: nil, name: nil, arguments: nil, text: text } if text.present? && result.tool_calls.empty?
      return if steps.empty?

      kept = { scribe_session_id: @session.id, created_at: Time.current }
      ScribeStep.upsert_all(steps.map { |step| step.merge(kept) }, unique_by: %i[scribe_session_id call_id],
                            on_duplicate: Arel.sql("text = COALESCE(excluded.text, scribe_steps.text)"))
    end

    def summaries
      @summaries ||= items.select { |item| item["summary"].is_a?(String) }
                          .to_h { |item| [ item["call_id"], item["summary"].truncate(MAX_SUMMARY_LENGTH, omission: "…") ] }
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
