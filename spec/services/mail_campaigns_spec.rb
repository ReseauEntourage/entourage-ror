require 'rails_helper'

describe MailCampaigns do
  # The campaign names written in the code: the `campaign_name:` of mailjet_email, and the
  # X-Mailjet-Campaign header of the mailers that do not go through it.
  def campaign_names_in_code
    Dir[Rails.root.join('app/**/*.rb')].flat_map do |file|
      source = File.read(file)

      source.scan(/campaign_name:\s*(?::|['"])([\w\#\{\}]+)/).flatten +
        source.scan(/'X-Mailjet-Campaign'\s*=>\s*(?::|['"])(\w+)/).flatten
    end.uniq
  end

  # "badge_warning_#{badge_tag}" => one name per reversible badge
  def expand(name)
    return [name] unless name.include?('#{')

    BadgeMailer::REVERSIBLE_BADGE_TAGS.map { |tag| name.gsub('#{badge_tag}', tag) }.tap do |names|
      raise "unknown interpolation in the campaign name #{name}" if names.any? { |n| n.include?('#{') }
    end
  end

  let(:names_in_code) { campaign_names_in_code.flat_map { |name| expand(name) } }
  let(:known) { described_class.active.map(&:name) + described_class::RETIRED.keys }

  it 'finds the campaigns of the code (otherwise the next examples prove nothing)' do
    expect(names_in_code).to include('welcome', 'planning_hebdo', 'org_admin_invitation', 'unread_reminder', 'badge_warning_voix_presente')
  end

  it 'knows every campaign of the code: a new email must be added to the registry' do
    expect(names_in_code - known).to be_empty
  end

  it 'tracks a campaign or retires it, not both' do
    expect(described_class.active.map(&:name) & described_class::RETIRED.keys).to be_empty
  end

  it 'has one entry per campaign' do
    names = described_class.active.map(&:name)

    expect(names.uniq).to eq names
  end

  it 'has the badge campaigns of every reversible badge' do
    BadgeMailer::REVERSIBLE_BADGE_TAGS.each do |tag|
      expect(described_class.find("badge_warning_#{tag}")).to be_present
      expect(described_class.find("badge_deactivated_#{tag}")).to be_present
    end
  end

  it 'gives every tracked campaign its trigger, and a rhythm that is nil or positive' do
    described_class.active.each do |campaign|
      expect(campaign.trigger).to be_present, campaign.name
      expect(campaign.silence_after).to(be_nil.or(be > 0), campaign.name)
    end
  end

  it 'does not track the campaigns that were removed on purpose' do
    expect(described_class.find('onboarding_j_8')).to be_nil
    expect(described_class.find('onboarding_j_14')).to be_nil
    expect(described_class.find('relance_j_20')).to be_nil
    expect(%w(onboarding_j_8 onboarding_j_14 relance_j_20)).to all(satisfy { |name| described_class.retired?(name) })
  end

  describe '.find / .retired?' do
    it { expect(described_class.find('welcome').templates).to eq [8166466] }
    it { expect(described_class.find('nope')).to be_nil }
    it { expect(described_class.retired?(:relance_j_20)).to eq true }
    it { expect(described_class.retired?('welcome')).to eq false }
  end
end
