class AiProvider < ApplicationRecord
  # gemini is the native Gemini API adapter, used for speech-to-text (Gemini
  # Transcribe). Gemini chat/vision models stay on their OpenAI-compatible
  # endpoint as an openai_compatible provider row.
  # vertex_ai is Google Cloud Vertex AI (service-account auth): Gemini chat/OCR
  # through its OpenAI-compatible endpoint and Gemini generateContent speech-to-text.
  KINDS = %w[openai_compatible anthropic sarvam azure_foundry gemini vertex_ai].freeze

  # API key encrypted at rest (Active Record Encryption).
  encrypts :api_key

  has_many :ai_models, dependent: :destroy

  validates :name, presence: true
  validates :kind, presence: true, inclusion: { in: KINDS }

  scope :active, -> { where(active: true) }
end
