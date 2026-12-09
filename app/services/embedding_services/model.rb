module EmbeddingServices
  # The local embedding model: the texts of the entraides are turned into vectors on our own servers
  # and are never sent to a third party.
  #
  # paraphrase-multilingual-mpnet-base-v2, quantized to 8 bits (about 270 MB), run by ONNX Runtime through
  # informers. It was chosen on spec/fixtures/semantic_matching/calibration.yml against multilingual-e5
  # (small and base) and paraphrase-multilingual-MiniLM-L12-v2: it ranks the right offer first most often,
  # and separates related and unrelated texts best.
  #
  # The model is loaded once per process, on first use: only the processes that embed pay its memory
  # (about 650 MB, 810 MB with Rails), that is the scheduled task semantic_matching:process_pending, in a
  # one-off dyno. The web dynos and the workers only read vectors.
  #
  # Its files are in EMBEDDING_MODEL_CACHE. When EMBEDDING_MODEL_BUCKET is set, they are fetched from that
  # S3 bucket at the first use of the process (ModelFiles); otherwise informers downloads them on first use,
  # from EMBEDDING_MODEL_HOST (a mirror of ours) or from Hugging Face by default. Only the model files are
  # downloaded: no text is sent.
  class Model
    NAME = ENV.fetch('EMBEDDING_MODEL', 'Xenova/paraphrase-multilingual-mpnet-base-v2')
    DTYPE = ENV.fetch('EMBEDDING_MODEL_DTYPE', 'q8')
    # 768 for mpnet, 384 for paraphrase-multilingual-MiniLM-L12-v2 (lighter: about 250 MB less memory,
    # a little less accurate on the calibration set). Changing the model re-embeds and purges the vectors.
    DIMENSIONS = Integer(ENV.fetch('EMBEDDING_MODEL_DIMENSIONS', '768'))

    # texts embedded per call: bounds the memory of a batch
    BATCH_SIZE = 16

    # one thread and no memory arena: the worker embeds one entraide at a time, memory matters more than speed
    SESSION_OPTIONS = { intra_op_num_threads: 1, inter_op_num_threads: 1, enable_cpu_mem_arena: false }.freeze

    # one lock to load the model once, another to run it one batch at a time
    LOAD_LOCK = Mutex.new
    RUN_LOCK = Mutex.new

    class << self
      # tests set a backend that does not load the model (spec/support/embedding_backend.rb)
      attr_writer :backend

      # identifies the vectors of this model: vectors of different models cannot be compared
      def id
        "#{NAME}:#{DTYPE}"
      end

      # @return [Array<Array<Float>>] one normalized vector per text, in the same order
      def embed texts
        model = backend

        texts.each_slice(BATCH_SIZE).flat_map do |batch|
          RUN_LOCK.synchronize { model.call(batch) }
        end
      end

      def backend
        @backend || LOAD_LOCK.synchronize { @backend ||= load_pipeline }
      end

      # loads the model now (and fetches its files), rather than at the first text: a task fails early, before it
      # has touched any record, when the model is not available
      def warm_up
        backend

        true
      end

      def cache_dir
        ENV.fetch('EMBEDDING_MODEL_CACHE', Rails.root.join('tmp', 'models').to_s)
      end

      private

      def load_pipeline
        require 'informers'

        Informers.cache_dir = cache_dir
        Informers.remote_host = ENV['EMBEDDING_MODEL_HOST'] if ENV['EMBEDDING_MODEL_HOST'].present?

        if ModelFiles.bucket_name
          # our bucket is the only source: a missing file is an error, not a silent download from elsewhere
          ModelFiles.new.fetch
          Informers.allow_remote_models = false
        end

        Informers.pipeline('embedding', NAME, dtype: DTYPE, session_options: SESSION_OPTIONS)
      end
    end
  end
end
