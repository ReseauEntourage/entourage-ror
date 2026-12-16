require 'rails_helper'

describe UserServices::CircleFinder do
  let(:user) { create(:pro_user) }
  let(:friend) { create(:pro_user) }
  let(:event_mate) { create(:pro_user) }
  let(:neighbor) { create(:pro_user) }
  let(:neighborhood) { create(:neighborhood) }
  # the creator of a neighborhood is automatically one of its accepted members
  let(:owner) { neighborhood.user }
  let(:conversation) { create(:conversation) }
  let(:outing) { create(:outing) }

  let(:circle) { described_class.new(user).call }

  before do
    allow_any_instance_of(User).to receive(:default_neighborhood).and_return(neighborhood)

    [user, friend].each { |u| create(:join_request, joinable: conversation, user: u, status: :accepted) }
    [user, event_mate, friend].each { |u| create(:join_request, joinable: outing, user: u, status: :accepted) }
    [user, neighbor, event_mate].each { |u| create(:join_request, joinable: neighborhood, user: u, status: :accepted) }
  end

  it { expect(circle.close).to match_array([friend]) }
  it { expect(circle.events).to match_array([event_mate]) }
  it { expect(circle.groups).to match_array([neighbor, owner]) }
  it { expect(circle.counts).to eq(close: 1, events: 1, groups: 2) }

  context 'a blocked user is hidden' do
    before { create(:user_blocked_user, user: user, blocked_user: neighbor) }

    it { expect(circle.groups).to match_array([owner]) }
  end

  context 'a pending member is ignored' do
    let(:pending) { create(:pro_user) }
    before { create(:join_request, joinable: neighborhood, user: pending, status: :pending) }

    it { expect(circle.groups).to match_array([neighbor, owner]) }
  end

  context 'without default neighborhood' do
    before { allow_any_instance_of(User).to receive(:default_neighborhood).and_return(nil) }

    it { expect(circle.groups).to be_empty }
  end

  context 'limit' do
    let(:circle) { described_class.new(user, limit: 1).call }
    before { create(:join_request, joinable: neighborhood, user: create(:pro_user), status: :accepted) }

    it { expect(circle.groups.to_a.count).to eq(1) }
    it { expect(circle.counts[:groups]).to eq(3) }
  end
end
