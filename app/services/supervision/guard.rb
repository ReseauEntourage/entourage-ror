module Supervision
  # Runs the supervision queries with their own statement timeout: the application
  # default (ACTIVERECORD_STATEMENT_TIMEOUT, 2s) is too short for an analysis, but an
  # analysis must never be able to hold a connection for long on the production
  # database either. Everything is read only.
  module Guard
    TIMEOUT = '8s'.freeze

    module_function

    def call(timeout: TIMEOUT)
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.connection.execute("SET LOCAL statement_timeout = '#{timeout}'")
        yield
      end
    rescue ActiveRecord::QueryCanceled
      raise Error, "analyse abandonnée : une requête a dépassé #{timeout}"
    end
  end
end
