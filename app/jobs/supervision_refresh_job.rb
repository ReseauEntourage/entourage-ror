# Computes one analysis of the supervision pages and stores it (Supervision::Snapshot), out of the
# web request: asked for when a page is opened while its snapshot is missing or due, or by the
# "Recalculer" button. Never retried: Snapshot.compute stores the failure, and the next scheduled
# run (or the next click) tries again.
class SupervisionRefreshJob
  include Sidekiq::Worker

  sidekiq_options retry: false, queue: :default

  def perform(key)
    Supervision::Snapshot.compute(key)
  end
end
