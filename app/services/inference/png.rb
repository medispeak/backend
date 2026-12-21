require "base64"
require "zlib"

module Inference
  # Accept only non-interlaced, 8-bit PNG inputs.
  # Pass only pixel data and the required header/end chunks to the provider.
  # A valid signature alone would allow attachments, text tags and even
  # arbitrary non-image payloads to ride along as images.
  class Png
    MAX_BYTES = 2.megabytes
    MAX_SIDE = 2048
    SIGNATURE = "\x89PNG\r\n\x1a\n".b.freeze
    CHANNELS = { 0 => 1, 2 => 3, 4 => 2, 6 => 4 }.freeze

    def self.decode(encoded)
      raise ArgumentError unless encoded.is_a?(String) && encoded.bytesize <= 4 * ((MAX_BYTES + 2) / 3)

      bytes = Base64.strict_decode64(encoded)
      raise ArgumentError unless bytes.bytesize <= MAX_BYTES && bytes.start_with?(SIGNATURE)

      new(bytes).decode
    rescue ArgumentError, Zlib::Error
      raise Request::Invalid
    end

    def initialize(bytes)
      @bytes = bytes
      @offset = SIGNATURE.bytesize
    end

    def decode
      type, header = read_chunk
      raise ArgumentError unless type == "IHDR" && header.bytesize == 13

      width, height, depth, color, compression, filter, interlace = header.unpack("NNCCCCC")
      channels = CHANNELS[color]
      raise ArgumentError unless channels && width.between?(1, MAX_SIDE) && height.between?(1, MAX_SIDE)
      raise ArgumentError unless [ depth, compression, filter, interlace ] == [ 8, 0, 0, 0 ]

      png = @bytes.byteslice(0, @offset)
      pixels = +"".b
      256.times do
        start = @offset
        type, data = read_chunk
        case type
        when "IDAT"
          pixels << data
        when "IEND"
          raise ArgumentError unless data.empty? && @offset == @bytes.bytesize
          check_pixels(pixels, width * channels + 1, height)
          return png << @bytes.byteslice(start...@offset)
        when /\A[a-z][A-Za-z]{3}\z/ # Discard ancillary chunks, including EXIF and text.
          next
        else
          raise ArgumentError
        end
        png << @bytes.byteslice(start...@offset)
      end
      raise ArgumentError
    end

    private

    def read_chunk
      raise ArgumentError if @offset + 12 > @bytes.bytesize
      size, type = @bytes.unpack("Na4", offset: @offset)
      raise ArgumentError if @offset + 12 + size > @bytes.bytesize
      data = @bytes.byteslice(@offset + 8, size)
      crc = @bytes.unpack1("N", offset: @offset + 8 + size)
      raise ArgumentError unless Zlib.crc32(data, Zlib.crc32(type)) == crc

      @offset += 12 + size
      [ type, data ]
    end

    # Check the decoded row layout without allocating an unbounded inflate.
    def check_pixels(data, row_length, height)
      stream = Zlib::Inflate.new
      count = 0
      stream.inflate(data) do |block|
        raise ArgumentError if count + block.bytesize > row_length * height
        (-count % row_length).step(block.bytesize - 1, row_length) do |offset|
          raise ArgumentError if block.getbyte(offset) > 4
        end
        count += block.bytesize
      end
      raise ArgumentError unless stream.finished? && stream.total_in == data.bytesize && count == row_length * height
    ensure
      stream&.close
    end
  end
end
