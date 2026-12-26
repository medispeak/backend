module Responses
  # Writes out one thing the clinician said, with the account's transcription
  # model. The recording is not kept.
  class Utterance < Request
    # A minute of the browser's 16 kHz WAV.
    MAX_AUDIO_BYTES = 2.megabytes

    private

    def function
      :asr
    end

    def configured?
      config.capability?(:can_transcribe)
    end

    def problem
      return "audio file is required" unless audio.respond_to?(:tempfile)
      return "unsupported audio content type: #{audio.content_type}" unless content_type

      "audio must be at most #{MAX_AUDIO_BYTES} bytes" if audio.size > MAX_AUDIO_BYTES
    end

    def perform
      @session.claim_modality("audio")
      with_named_copy do |file|
        Llm::Caller.transcribe(
          config, file, language: language, mode: config.responses_asr_mode, audio_seconds: audio_seconds
        )
      end
    end

    # Providers go by the extension, which a browser's recording may not have.
    def with_named_copy
      extension = Scribe::AudioSource.extension_for(audio.original_filename, content_type)
      Tempfile.create([ "utterance", extension ], binmode: true) do |file|
        IO.copy_stream(audio.path, file)
        file.rewind
        yield file
      end
    end

    def serialize(result)
      { text: result.text.to_s.strip }
    end

    def audio
      @params[:audio]
    end

    def content_type
      type = audio.content_type.to_s.split(";").first
      type if ScribeSession::ALLOWED_AUDIO_TYPES.include?(type)
    end

    # Providers take one hint. With several languages, detecting is safer.
    def language
      languages = Array(@params[:languages]).grep(/\A[a-z]{2}\z/)
      languages.first if languages.one?
    end

    def audio_seconds
      blob = ActiveStorage::Blob.new(filename: audio.original_filename, content_type: content_type, byte_size: audio.size)
      Scribe::AudioDuration.for_blob(blob, file: audio.tempfile).seconds
    end
  end
end
