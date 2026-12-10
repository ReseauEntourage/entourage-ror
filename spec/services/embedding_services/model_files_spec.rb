require 'rails_helper'

describe EmbeddingServices::ModelFiles do
  let(:cache_dir) { Dir.mktmpdir }
  let(:name) { 'Xenova/some-model' }
  let(:files) { described_class.filenames(dtype: 'q8') }

  # an S3 bucket in memory: the objects know their size, and the transfer manager (the same double, like the
  # real one it reads and writes the bucket) copies their content from and to the disk
  class FakeBucket
    FakeObject = Struct.new(:contents) do
      def exists? = !contents.nil?
      def content_length = contents.bytesize
    end

    attr_reader :uploads, :bucket_name

    def initialize(contents = {})
      @contents = contents
      @uploads = {}
      @bucket_name = 'fake-bucket'
    end

    def object(key)
      FakeObject.new(@contents[key])
    end

    def download_file(path, bucket:, key:)
      raise ArgumentError, bucket unless bucket == bucket_name

      File.write(path, @contents.fetch(key))
    end

    def upload_file(path, bucket:, key:)
      raise ArgumentError, bucket unless bucket == bucket_name

      uploads[key] = File.read(path)
    end
  end

  after { FileUtils.rm_rf(cache_dir) }

  def model_files(bucket)
    described_class.new(bucket: bucket, transfer_manager: bucket, name: name, dtype: 'q8', cache_dir: cache_dir, prefix: 'mirror')
  end

  def full_bucket
    FakeBucket.new(files.to_h { |file| ["mirror/#{name}/#{file}", "content of #{file}"] })
  end

  it 'lists the files informers asks for, the model file following the dtype' do
    expect(files).to eq %w[config.json tokenizer.json tokenizer_config.json onnx/model_quantized.onnx]
    expect(described_class.filenames(dtype: 'fp32').last).to eq 'onnx/model.onnx'
  end

  describe '#fetch' do
    it 'downloads the files in the layout of the cache of informers' do
      expect(model_files(full_bucket).fetch).to eq files

      expect(File.read("#{cache_dir}/#{name}/onnx/model_quantized.onnx")).to eq 'content of onnx/model_quantized.onnx'
      expect(File.read("#{cache_dir}/#{name}/tokenizer.json")).to eq 'content of tokenizer.json'
    end

    it 'keeps no temporary file' do
      model_files(full_bucket).fetch

      expect(Dir.glob("#{cache_dir}/**/*.part")).to be_empty
    end

    it 'does not download again the files that are already there' do
      model_files(full_bucket).fetch

      expect(model_files(full_bucket).fetch).to be_empty
    end

    it 'downloads again a file whose size differs' do
      model_files(full_bucket).fetch
      File.write("#{cache_dir}/#{name}/tokenizer.json", 'truncated')

      expect(model_files(full_bucket).fetch).to eq ['tokenizer.json']
      expect(File.read("#{cache_dir}/#{name}/tokenizer.json")).to eq 'content of tokenizer.json'
    end

    it 'fails, naming the file, when the bucket does not have it' do
      bucket = FakeBucket.new('mirror/Xenova/some-model/config.json' => '{}')

      expect { model_files(bucket).fetch }.to raise_error(described_class::MissingFile, /tokenizer\.json/)
    end
  end

  describe '#publish' do
    it 'uploads the files of the cache under the prefix of the bucket' do
      files.each do |file|
        FileUtils.mkdir_p(File.dirname("#{cache_dir}/#{name}/#{file}"))
        File.write("#{cache_dir}/#{name}/#{file}", "local #{file}")
      end
      bucket = FakeBucket.new

      keys = model_files(bucket).publish

      expect(keys).to eq files.map { |file| "mirror/#{name}/#{file}" }
      expect(bucket.uploads['mirror/Xenova/some-model/config.json']).to eq 'local config.json'
    end
  end

  describe '.bucket_name' do
    it 'is the mirror only when configured' do
      expect(described_class.bucket_name).to be_nil

      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('EMBEDDING_MODEL_BUCKET').and_return('our-bucket')

      expect(described_class.bucket_name).to eq 'our-bucket'
    end
  end
end
