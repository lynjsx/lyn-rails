# frozen_string_literal: true

module Lyn
  module Runtime
    # Semantic stacking layers with SSR + browser parity (`z_index`, `z_index_next`, `z_index_release`).
    module ZIndex
      LAYERS = {
        "base" => 0,
        "dropdown" => 1000,
        "sticky" => 1100,
        "overlay" => 1200,
        "modal" => 1300,
        "popover" => 1400,
        "toast" => 1500,
        "tooltip" => 1600
      }.freeze

      class << self
        def store
          Thread.current[:lyn_z_index] ||= {}
        end

        def reset!
          Thread.current[:lyn_z_index] = {}
        end

        def get(layer = :base, offset = 0)
          LAYERS.fetch(layer.to_s, 0) + offset.to_i
        end

        def next(layer = :modal)
          key = layer.to_s
          cur = store.fetch(key, get(key))
          nxt = cur + 1
          store[key] = nxt
          nxt
        end

        def release(layer, value)
          key = layer.to_s
          if store[key] == value
            store[key] = [get(key), value - 1].max
          end
          nil
        end
      end
    end
  end
end
