module EmbeddingServices
  # The files of the local model (Model), and their mirror in our own S3 bucket.
  #
  # The processes that embed run in one-off dynos (Heroku Scheduler) whose disk is empty at each start: the
  # files are fetched from the bucket each time, in the same region, rather than from Hugging Face. The bucket
  # also freezes the exact bytes we calibrated the thresholds on, and keeps working if Hugging Face does not.
  #
  # Without EMBEDDING_MODEL_BUCKET (development, tests), nothing changes: the files are downloaded from
  # Hugging Face (or EMBEDDING_MODEL_HOST) on first use, by informers.
  #
  # Layout of the bucket: <EMBEDDING_MODEL_PREFIX>/<model name>/<file>, the layout of Hugging Face, e.g.
  #   embedding-models/Xenova/paraphrase-multilingual-mpnet-base-v2/onnx/model_quantized.onnx
  #
  # The files are not personal data: the bucket needs no particular protection beyond a private bucket.
  class ModelFiles
    DEFAULT_PREFIX = 'embedding-models'.freeze

    class MissingFile < StandardError; end

    def self.bucket_name
      ENV['EMBEDDING_MODEL_BUCKET'].presence
    end

    def self.prefix
      ENV.fetch('EMBEDDING_MODEL_PREFIX', DEFAULT_PREFIX)
    end

    # the model and its tokenizer, as informers asks for them
    def self.filenames dtype: Model::DTYPE
      suffix = Informers::Utils::DEFAULT_DTYPE_SUFFIX_MAPPING.fetch(dtype.to_sym)

      ['config.json', 'tokenizer.json', 'tokenizer_config.json', "onnx/model#{suffix}.onnx"]
    end

    # @param bucket anything that answers #bucket_name and #object(key): Storage::Bucket, a double in the tests
    # @param transfer_manager anything that answers #upload_file and #download_file like Aws::S3::TransferManager
    def initialize bucket: nil, transfer_manager: nil, name: Model::NAME, dtype: Model::DTYPE, cache_dir: nil, prefix: self.class.prefix
      @bucket = bucket
      @transfer_manager = transfer_manager
      @name = name
      @dtype = dtype
      @cache_dir = cache_dir
      @prefix = prefix
    end

    # Brings the files of the bucket to the cache of informers, those that are missing or whose size differs.
    # The transfer manager writes to a temporary file and moves it into place once complete: an interrupted
    # download never leaves a truncated model behind.
    # @return [Array<String>] the files downloaded
    def fetch
      self.class.filenames(dtype: dtype).select do |filename|
        object = bucket.object(key(filename))
        raise MissingFile, "s3://#{bucket_name}/#{key(filename)} does not exist (rake semantic_matching:publish_model)" unless object.exists?

        path = local_path(filename)
        next false if File.exist?(path) && File.size(path) == object.content_length

        download(filename, path)
        true
      end
    end

    # Uploads the files of the cache to the bucket, downloading them from Hugging Face first when they are missing.
    # @return [Array<String>] the keys uploaded
    def publish
      self.class.filenames(dtype: dtype).map do |filename|
        path = ensure_local(filename)
        transfer_manager.upload_file(path, bucket: bucket.bucket_name, key: key(filename))

        key(filename)
      end
    end

    def key filename
      [prefix, name, filename].join('/')
    end

    def local_path filename
      File.join(cache_dir, name, filename)
    end

    private

    attr_reader :name, :dtype, :prefix

    def bucket
      @bucket ||= Storage::Bucket.new(self.class.bucket_name || raise(ArgumentError, 'EMBEDDING_MODEL_BUCKET is not set'))
    end

    def bucket_name
      self.class.bucket_name
    end

    # Aws::S3::Object#upload_file and #download_file are deprecated by the SDK in favour of the transfer manager.
    # Built after the bucket: Storage::Bucket sets the region and the credentials of the SDK.
    def transfer_manager
      bucket
      @transfer_manager ||= Aws::S3::TransferManager.new
    end

    def cache_dir
      @cache_dir ||= Model.cache_dir
    end

    def download filename, path
      FileUtils.mkdir_p(File.dirname(path))

      transfer_manager.download_file(path, bucket: bucket.bucket_name, key: key(filename))
    end

    # the file of the cache, fetched from the hub of informers when it is not there yet
    def ensure_local filename
      path = local_path(filename)
      return path if File.exist?(path)

      Informers.remote_host = ENV['EMBEDDING_MODEL_HOST'] if ENV['EMBEDDING_MODEL_HOST'].present?
      Informers::Utils::Hub.get_model_file(name, filename, true, cache_dir: cache_dir)

      path
    end
  end
end
