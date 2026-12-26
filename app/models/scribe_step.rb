# One thing a voice assistant did or said in a session whose conversation is
# kept (see Responses): a call of one of the client's functions, with what the
# client says came of it as `text`, or a message, which is only `text`.
class ScribeStep < ApplicationRecord
  belongs_to :scribe_session
end
