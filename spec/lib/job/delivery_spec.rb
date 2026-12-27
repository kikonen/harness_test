# frozen_string_literal: true

require 'spec_helper'
require 'logger'
require 'job'
require 'job_registry'

RSpec.describe Job::Delivery do
  # A spec drives the Delivery instance Job#initialize builds for every job,
  # reached through job.delivery on a registry-built job: the queue is the
  # job's, the count and the ask ledger the instance's.
  let(:registry) { JobRegistry.new(logger: Logger.new(File::NULL)) }

  def add(node_kind, **kwargs)
    registry.add_job(kind: node_kind, **kwargs)
  end

  describe '#deliver' do
    it 'counts the value and hands it back' do
      delivery = add(:main).delivery
      expect(delivery.pending_peer_deliveries).to eq(0)
      expect(delivery.deliver(:answer)).to eq(:answer)
      expect(delivery.pending_peer_deliveries).to eq(1)
    end

    it 'names the requesting job as the default sender' do
      parent = add(:main)
      child = add(:sub_agent, requested_by: parent)
      delivery = child.delivery
      delivery.deliver('result')
      found = delivery.peek_deliveries_from([parent.id])
      expect(found[parent.id].payload).to eq('result')
    end

    it 'rides the correlation through to the held event' do
      delivery = add(:main).delivery
      delivery.deliver('answer', from: 7, correlation: 'ask-1')
      found = delivery.peek_deliveries_from([7])
      expect(found[7].correlation).to eq('ask-1')
    end
  end

  describe '#take_held_notes' do
    it 'hands back held submits and deliveries in arrival order' do
      job = add(:main)
      delivery = job.delivery
      job.submit('a user line')
      delivery.deliver('a peer answer', from: 7)
      expect(delivery.take_held_notes).to eq(
        [['a user line', :note],
         ["#{Job::PEER_MESSAGE_PREFIX} (job #7): a peer answer", :peer]]
      )
      expect(delivery.pending_peer_deliveries).to eq(0)
    end
  end

  describe '#take_peer_messages' do
    it 'takes the deliveries but keeps the user submit staged' do
      job = add(:main)
      delivery = job.delivery
      job.submit('a user line')
      delivery.deliver('a peer answer', from: 7)
      expect(delivery.take_peer_messages).to eq(
        [["#{Job::PEER_MESSAGE_PREFIX} (job #7): a peer answer", :peer]]
      )
      expect(delivery.take_held_notes).to eq([['a user line', :note]])
    end
  end

  describe '#peek_deliveries_from' do
    it 'peeks held deliveries without consuming them' do
      delivery = add(:main).delivery
      peer = add(:sub_agent)
      delivery.deliver('first', from: peer.id)
      found = delivery.peek_deliveries_from([peer.id])
      expect(found.keys).to eq([peer.id])
      expect(delivery.pending_peer_deliveries).to eq(1)
      expect(delivery.take_peer_messages.size).to eq(1)
    end
  end

  describe '#await_deliveries' do
    it 'claims a held delivery and drops the count' do
      job = add(:main)
      delivery = job.delivery
      peer = add(:sub_agent)
      delivery.deliver('answer', from: peer.id)
      result = delivery.await_deliveries([peer.id], all: true, timeout: 0.2)
      expect(result[:deliveries][peer.id].payload).to eq('answer')
      expect(delivery.pending_peer_deliveries).to eq(0)
    end

    it 'with all false claims only the first delivery, leaving the rest staged' do
      delivery = add(:main).delivery
      peer = add(:sub_agent)
      delivery.deliver('first', from: peer.id)
      delivery.deliver('second', from: peer.id)
      result = delivery.await_deliveries([peer.id], all: false, timeout: 0.2)
      expect(result[:deliveries][peer.id].payload).to eq('first')
      expect(delivery.pending_peer_deliveries).to eq(1)
    end

    it 'times out carrying no dead lists when nothing arrives' do
      delivery = add(:main).delivery
      peer = add(:sub_agent)
      result = delivery.await_deliveries([peer.id], all: true, timeout: 0.1)
      expect(result[:deliveries]).to eq({})
      expect(result[:gone]).to eq([])
      expect(result[:finished]).to eq([])
    end

    it 'does not wait to the deadline for a member that is finished' do
      delivery = add(:main).delivery
      peer = add(:sub_agent)
      peer.finish
      result = delivery.await_deliveries([peer.id], all: true, timeout: 5)
      expect(result[:finished]).to eq([peer.id])
      expect(result[:deliveries]).to eq({})
    end

    it 'does not wait for a member the registry no longer knows' do
      delivery = add(:main).delivery
      result = delivery.await_deliveries([99], all: true, timeout: 5)
      expect(result[:gone]).to eq([99])
      expect(result[:deliveries]).to eq({})
    end
  end

  describe 'the ask ledger' do
    it 'labels the answer with the ask it answers' do
      delivery = add(:main).delivery
      delivery.note_asked(7, 'ping')
      delivery.deliver('pong', from: 7)
      expect(delivery.take_peer_messages).to eq(
        [["#{Job::PEER_MESSAGE_PREFIX} (job #7, answering: ping): pong", :peer]]
      )
    end

    it 'does not record a blank ask' do
      delivery = add(:main).delivery
      delivery.note_asked(7, '   ')
      delivery.deliver('pong', from: 7)
      expect(delivery.take_peer_messages.first.first)
        .to eq("#{Job::PEER_MESSAGE_PREFIX} (job #7): pong")
    end

    it 'drops a close that answers no standing ask' do
      delivery = add(:main).delivery
      delivery.deliver(nil, from: 7)
      expect(delivery.take_peer_messages).to eq([])
    end

    it 'injects a close while its ask still stands' do
      delivery = add(:main).delivery
      delivery.note_asked(7, 'ping')
      delivery.deliver(nil, from: 7)
      expect(delivery.take_peer_messages).to eq(
        [["#{Job::PEER_MESSAGE_PREFIX} (job #7, closed without answering: ping)", :peer]]
      )
    end

    it 'consumes the ask on claim, so a later close is not owed' do
      delivery = add(:main).delivery
      delivery.note_asked(7, 'ping')
      delivery.deliver('pong', from: 7)
      delivery.take_peer_messages
      delivery.deliver(nil, from: 7)
      expect(delivery.take_peer_messages).to eq([])
    end
  end

  describe '#pending_peer_deliveries' do
    it 'counts every delivery nobody has claimed yet' do
      delivery = add(:main).delivery
      delivery.deliver(:a, from: 1)
      delivery.deliver(:b, from: 2)
      expect(delivery.pending_peer_deliveries).to eq(2)
      delivery.take_peer_messages
      expect(delivery.pending_peer_deliveries).to eq(0)
    end
  end
end
