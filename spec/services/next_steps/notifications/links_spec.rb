require 'rails_helper'

# 8.1: the digest links go straight to the target, so that a phone opens the app
RSpec.describe NextSteps::Notifications::Links do
  around { |example| with_env('MOBILE_HOST' => 'https://www.entourage.social', 'NEXT_STEPS_VOLUNTEER_URL' => 'https://example.org/webinaire') { example.run } }

  def link kind, target = nil, target_ids: []
    described_class.for(NextSteps::Notifications::Item.new(kind: kind, target: target, target_ids: target_ids))
  end

  it 'links an event, a request for help and a group to their public address' do
    event = create(:outing)
    action = create(:solicitation)
    group = create(:neighborhood)

    expect(link('outing', event)).to eq("https://www.entourage.social/app/outings/#{event.uuid_v2}")
    expect(link('action', action)).to eq("https://www.entourage.social/app/solicitations/#{action.uuid_v2}")
    expect(link('neighborhood', group)).to eq("https://www.entourage.social/app/neighborhoods/#{group.uuid_v2}")
    expect(link('post_message', group)).to eq("https://www.entourage.social/app/neighborhoods/#{group.uuid_v2}")
  end

  it 'links a reading path to its first reading' do
    first, second = create_list(:resource, 2)

    expect(link('content_path', target_ids: [first.id, second.id])).to eq("https://www.entourage.social/app/resources/#{first.uuid_v2}")
  end

  it 'links the types without a screen of their own to the closest one' do
    expect(link('poi', create(:poi))).to eq('https://www.entourage.social/app/map')
    expect(link('smalltalk')).to eq('https://www.entourage.social/app/good-waves')
    expect(link('become_ambassador')).to eq('https://example.org/webinaire')
  end

  it 'falls back on the home of the app' do
    expect(link('outing', nil)).to eq('https://www.entourage.social/app/')
    expect(link('content_path', target_ids: [0])).to eq('https://www.entourage.social/app/')

    with_env('NEXT_STEPS_VOLUNTEER_URL' => nil) do
      expect(link('become_ambassador')).to eq('https://www.entourage.social/app/')
    end
  end

  it 'never puts a token in a link' do
    links = [link('outing', create(:outing)), link('neighborhood', create(:neighborhood)), link('smalltalk')]

    expect(links).to all(satisfy { |url| !url.include?('auth') && !url.include?('token') })
  end
end
