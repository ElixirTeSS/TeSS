require 'test_helper'

class ZenodoIngestorTest < ActiveSupport::TestCase
  setup do
    @user = users(:regular_user)
    @content_provider = content_providers(:portal_provider)
    mock_ingestions
    mock_timezone # System time zone should not affect test result

    webmock('https://zenodo.org/api/communities/digiresacademy', 'zenodo_community.json')
    webmock('https://zenodo.org/api/communities/97d5711f-de78-4338-9fe1-e7daea92473e/records', 'zenodo_ardc.json')
    webmock('https://zenodo.org/api/communities/97d5711f-de78-4338-9fe1-e7daea92473e/records?size=25', 'zenodo_ardc.json')
    webmock('https://zenodo.org/api/records/24845815', 'zenodo_record.json')
    webmock('https://zenodo.org/api/records/24845815?version=1', 'zenodo_record.json')
    WebMock.stub_request(:get, 'https://zenodo.org/api/communities/missing').to_return(status: 404)
    WebMock.stub_request(:get, 'https://zenodo.org/api/records/999999').to_return(status: 404)
    WebMock.stub_request(:get, 'https://zenodo.org/api/communities/empty').to_return(body: '{"links": {}}')
  end

  teardown do
    reset_timezone
  end

  test 'can ingest materials from zenodo' do
    source = @content_provider.sources.build(
      url: 'https://zenodo.org/api/records/?communities=ardc',
      method: 'zenodo',
      enabled: true
    )

    ingestor = Ingestors::ZenodoIngestor.new

    # check materials don't exist
    refute Material.where(title: 'My First Material', url: 'https://app.com/materials/material1.html').any?

    # run task
    assert_difference('Material.count', 50) do
      freeze_time(2019) do
        ingestor.read(source.url)
        ingestor.write(@user, @content_provider)
      end
    end

    assert_equal 50, ingestor.materials.count
    assert ingestor.events.empty?
    assert_equal 50, ingestor.stats[:materials][:added]
    assert_equal 0, ingestor.stats[:materials][:updated]
    assert_equal 0, ingestor.stats[:materials][:rejected]

    # check material added successfully
    material = get_zenodo_id(10656276, 'Australian national Persistent Identifier (PID) strategy 2024', 'Portal Provider')
    assert !material.description.nil?, 'material description is nil!'
    assert !material.keywords.nil?, 'material keywords is nil'
    assert_equal 3, material.keywords.size, 'material keywords count not matched.'
    assert material.keywords.include?('Persistent Identifier'), 'material keyword[Persistent Identifier] missing.'
    assert material.keywords.include?('PID'), 'material keyword[PID] missing.'
    assert_equal 'CC-BY-4.0', material.licence, 'material licence not matched'
    assert_equal 'active', material.status, 'material status not matched'
    assert_equal 1, material.authors.size, 'material authors count not matched.'
    assert material.authors.any? { |a| a.display_name == 'Australian Research Data Commons' }, 'author not found'
    assert_equal '10.5281/zenodo.10656276', material.doi, 'material.doi not matched.'

    # check material with contributors
    material = get_zenodo_id(10525947, 'HASS and Indigenous Research Data Commons co-design framework', 'Portal Provider')
    assert !material.description.nil?, 'material description is nil!'
    assert !material.contributors.nil?, 'material contributors is nil'
    assert_equal 3, material.contributors.size, 'material contributors count not matched!'
    assert material.contributors.any? { |c| c.display_name == 'Burton, Nichola' }, 'material contributors[0] missing.'
    assert material.contributors.any? { |c| c.display_name == 'Fewster, Jennifer' }, 'material contributors[2] missing.'
    assert_equal '10.5281/zenodo.10525947', material.doi, 'material.doi not matched.'

    # check material from page 2
    material = get_zenodo_id(10052012, 'Privacy focused health data storage and access control through personal online datastores', 'Portal Provider')
    assert material.authors.any? { |a| a.display_name == 'Vidanage, Anushka' && a.orcid == '0000-0002-5386-5871' }, 'author with ORCID not found'
  end

  test 'should ingest the same community materials from user and API URLs' do
    records_url = 'https://zenodo.org/api/communities/97d5711f-de78-4338-9fe1-e7daea92473e/records'

    ['', '/?size=25'].each do |suffix|
      user_ingestor = Ingestors::ZenodoIngestor.new
      api_ingestor = Ingestors::ZenodoIngestor.new
      user_ingestor.read("https://zenodo.org/communities/digiresacademy/records#{suffix}")
      api_ingestor.read("#{records_url}#{suffix.delete_prefix('/')}")

      assert_equal 50, user_ingestor.materials.size
      assert_equal api_ingestor.materials.map(&:to_h), user_ingestor.materials.map(&:to_h)
      assert_empty user_ingestor.messages
    end
  end

  test 'should ingest the same single material from user and API URLs' do
    api_url = 'https://zenodo.org/api/records/24845815'

    ['', '/?version=1'].each do |suffix|
      user_ingestor = Ingestors::ZenodoIngestor.new
      api_ingestor = Ingestors::ZenodoIngestor.new
      user_ingestor.read("https://zenodo.org/records/24845815#{suffix}")
      api_ingestor.read("#{api_url}#{suffix.delete_prefix('/')}")

      assert_equal 1, user_ingestor.materials.size
      assert_equal api_ingestor.materials.map(&:to_h), user_ingestor.materials.map(&:to_h)
      assert_equal 'Active Learning: Train the Trainer Session on Didactics (Slides and ICAP Rubric Annex)', user_ingestor.materials.first.title
      assert_empty user_ingestor.messages
    end
  end

  test 'should report unavailable community and record responses' do
    ['https://zenodo.org/communities/missing/records', 'https://zenodo.org/records/999999'].each do |url|
      ingestor = Ingestors::ZenodoIngestor.new
      ingestor.read(url)

      assert_empty ingestor.materials
      assert ingestor.messages.any? { |message| message.include?("Couldn't open URL") }
    end
  end

  test 'should report a community without a records link' do
    ingestor = Ingestors::ZenodoIngestor.new
    ingestor.read('https://zenodo.org/communities/empty/records')

    assert_empty ingestor.materials
    assert ingestor.messages.any? { |message| message.include?('records') }
  end

  private

  def webmock(url, filename)
    file = Rails.root.join('test', 'fixtures', 'files', 'ingestion', filename)
    WebMock.stub_request(:get, url).to_return(status: 200, headers: {}, body: file.read)
  end

  def get_zenodo_id(id, title, provider)
    url = "https://zenodo.org/records/#{id}"
    materials = Material.where(title: title, url: url)
    assert !materials.nil?, "Post-task: Material title[#{title}] search error."
    assert_equal 1, materials.size, "Post-task: materials search title[#{title}] found nothing"
    material = materials.first
    assert !material.nil?, "Post-task: first material from search title[#{title}] in nil."
    assert_equal title, material.title, 'material title not matched!'
    assert_equal url, material.url, 'material url not matched!'
    assert !material.content_provider.nil?, 'material provider is nil.'
    assert_equal provider, material.content_provider.title, 'material provider not matched'
    material
  end
end
