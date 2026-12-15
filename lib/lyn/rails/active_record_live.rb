# frozen_string_literal: true

require_relative "../runtime/live_hub"

module Lyn
  module Rails
    # ActiveRecord model concern that automatically broadcasts `Lyn::Live` notifications
    # on commit so any `.lynr` component using `live(Order.recent)` updates in real time!
    #
    #   class Order < ApplicationRecord
    #     include Lyn::Rails::LiveModel
    #   end
    module LiveModel
      def self.included(base)
        if base.respond_to?(:after_commit)
          base.after_commit :_lyn_broadcast_live_commit
        end
        base.extend(ClassMethods)
      end

      module ClassMethods
        def lyn_live_channel
          respond_to?(:table_name) ? table_name.to_s : name.to_s.split("::").last.downcase + "s"
        end

        # Wrap read queries or call `Order.lyn_track` inside `live(...)` helpers so Lyn
        # auto-subscribes components to this model's table channel.
        def lyn_track(id = nil)
          ch = id ? "#{lyn_live_channel}:#{id}" : lyn_live_channel
          Lyn::Runtime::LiveHub.record_read(ch)
          self
        end
      end

      private

      def _lyn_broadcast_live_commit
        ch = self.class.lyn_live_channel
        rec_id = respond_to?(:id) ? id : nil
        Lyn::Runtime::LiveHub.notify(ch, { "id" => rec_id })
        Lyn::Runtime::LiveHub.notify("#{ch}:#{rec_id}", { "id" => rec_id }) if rec_id
      end
    end
  end
end
