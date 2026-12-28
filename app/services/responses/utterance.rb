module Responses
  # Writes out one thing the clinician said, with the account's transcription
  # model.
  class Utterance < Request
    # A minute of the browser's 16 kHz WAV.
    MAX_AUDIO_BYTES = 2.megabytes
    TURN = /\A\d{1,9}\z/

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

      return "audio must be at most #{MAX_AUDIO_BYTES} bytes" if audio.size > MAX_AUDIO_BYTES

      "turn must be a whole number" unless @params[:turn].blank? || TURN.match?(@params[:turn].to_s)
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

    def keep(result)
      text = result.text.to_s.strip
      return if text.empty?

      segment = @session.transcript_segments.find_or_initialize_by(seq: turn)
      # Its start was answered after all of it.
      return if segment.persisted? && segment.duration_seconds.to_f > audio_seconds.to_f

      # A recording of only its start does not go with this text.
      segment.update!(
        status: "done", text: text, language: result.language, provider: result.provider, model: result.model,
        content_type: content_type, duration_seconds: audio_seconds, transcribed_at: Time.current, data: nil
      )
      audio.rewind
      # Read now: the upload is gone once the request is over.
      file = { io: StringIO.new(audio.read), filename: audio.original_filename, content_type: content_type }
      @later = -> { store(file, segment) }
    end

    # Uploading can take as long as writing it out did. Without the recording,
    # the text is still kept.
    def store(file, segment)
      blob = ActiveStorage::Blob.transaction { ActiveStorage::Blob.create_and_upload!(**file) }
      @session.with_lock do
        # Since then the utterance can have been sent again.
        current = @session.transcript_segments.find_by(id: segment.id, transcribed_at: segment.transcribed_at)
        current ? current.update!(data: blob) : blob.purge
      end
    rescue StandardError => e
      log_not_kept("recording", e)
      discard(blob)
    end

    def discard(blob)
      blob&.purge
    rescue StandardError => e
      Rails.logger.error("Responses: recording #{blob.key} not deleted for session=#{@session.id}: #{e.class}")
    end

    def turn
      @params[:turn].presence || (@session.transcript_segments.maximum(:seq) || -1).succ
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
      @audio_seconds ||= begin
        blob = ActiveStorage::Blob.new(filename: audio.original_filename, content_type: content_type, byte_size: audio.size)
        Scribe::AudioDuration.for_blob(blob, file: audio.tempfile).seconds
      end
    end
  end
end
