# A voice assistant made of an account's transcription and structuring models.
# The browser cuts the speech into utterances, has each one written out
# (Responses::Utterance), and then asks for one step at a time (Responses::Step):
# which of its functions to call next, or what to say.
#
# Nothing of the conversation is stored. The browser sends it with every step.
module Responses
end
