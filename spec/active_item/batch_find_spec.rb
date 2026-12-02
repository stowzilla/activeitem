# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'ActiveItem batch_find' do
  let(:dynamo_client) { @dynamo_client }

  # The suite's after hook truncates tables with a scan, so check scans before it runs.
  def expect_no_scan
    allow(dynamo_client).to receive(:scan).and_call_original
    yield
    expect(dynamo_client).not_to have_received(:scan)
  end

  let(:model_class) do
    Class.new(ActiveItem::Base) do
      self.table_name = "#{TABLE_PREFIX}-widgets"
      attr_accessor :name

      def self.name
        'Widget'
      end
    end.tap { |klass| klass.dynamodb = dynamo_client }
  end

  it 'returns multiple records by ID' do
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w1', 'name' => 'Alpha' })
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w2', 'name' => 'Beta' })

    results = model_class.batch_find(%w[w1 w2])
    expect(results.length).to eq(2)
    expect(results.map(&:name)).to contain_exactly('Alpha', 'Beta')
  end

  it 'returns empty array for empty input' do
    expect(model_class.batch_find([])).to eq([])
  end

  it 'silently skips IDs not found' do
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w1', 'name' => 'Alpha' })

    results = model_class.batch_find(%w[w1 missing])
    expect(results.length).to eq(1)
    expect(results.first.name).to eq('Alpha')
  end

  it 'marks returned records as persisted' do
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w1', 'name' => 'Alpha' })

    results = model_class.batch_find(['w1'])
    expect(results.first.persisted?).to be true
  end

  it 'loads a scalar where(id:) with BatchGetItem and does not scan' do
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w1', 'name' => 'Alpha' })
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w2', 'name' => 'Beta' })

    expect_no_scan do
      expect(dynamo_client).to receive(:batch_get_item).and_call_original

      expect(model_class.where(id: 'w1').map(&:name)).to eq(['Alpha'])
    end
  end

  it 'returns nothing for a missing id without scanning' do
    expect_no_scan do
      expect(model_class.where(id: 'missing').to_a).to eq([])
      expect(model_class.where(id: 'missing').count).to eq(0)
    end
  end

  it 'filters the other conditions after the batch get' do
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w1', 'name' => 'Alpha' })
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w2', 'name' => 'Beta' })

    expect_no_scan do
      expect(model_class.where(id: %w[w1 w2], name: 'Alpha').map(&:id)).to eq(['w1'])
      expect(model_class.where(id: %w[w1 w2]).not(name: 'Alpha').map(&:name)).to eq(['Beta'])
    end
  end

  it 'keeps the ids when a where(id: [ids]) is chained' do
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w1', 'name' => 'Alpha' })
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w2', 'name' => 'Beta' })
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w3', 'name' => 'Gamma' })

    expect_no_scan do
      expect(model_class.where(id: %w[w1 w2]).not(name: 'Alpha').map(&:id)).to eq(['w2'])
      expect(model_class.where(id: %w[w1 w2]).where(name: 'Gamma').to_a).to eq([])
      expect(model_class.where(id: %w[w1 w2 w3]).limit(2).to_a.length).to eq(2)
    end
  end

  it 'reads the items once for empty? then each' do
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w1', 'name' => 'Alpha' })

    expect(dynamo_client).to receive(:batch_get_item).once.and_call_original
    relation = model_class.where(id: %w[w1 w2])
    expect(relation.empty?).to be false
    expect(relation.map(&:name)).to eq(['Alpha'])
  end

  it 'falls back to the scan for a key of the wrong type' do
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w1', 'name' => 'Alpha' })

    expect(model_class.where(id: 123).to_a).to eq([])
    expect(model_class.where(id: 123).count).to eq(0)
  end

  it 'counts a primary-key where without scanning' do
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w1', 'name' => 'Alpha' })
    dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => 'w2', 'name' => 'Beta' })

    expect_no_scan do
      expect(dynamo_client).to receive(:batch_get_item).and_call_original.at_least(:once)

      expect(model_class.where(id: 'w1').count).to eq(1)
      expect(model_class.where(id: %w[w1 w2], name: 'Alpha').count).to eq(1)
    end
  end

  it 'batches requests in chunks of 100' do
    101.times { |i| dynamo_client.put_item(table_name: "#{TABLE_PREFIX}-widgets", item: { 'id' => "w#{i}", 'name' => "Item #{i}" }) }

    ids = 101.times.map { |i| "w#{i}" }
    results = model_class.batch_find(ids)
    expect(results.length).to eq(101)
  end
end
