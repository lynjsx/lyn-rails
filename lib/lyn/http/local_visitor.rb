# frozen_string_literal: true

require "ipaddr"

module Lyn
  module Http
    # Whether a request comes from this computer, for what only the developer may use: Lyn Studio, the hot reloader's
    # address, the Admin Console without a password and its quick sign-in.
    #
    # A connection from 127.0.0.1 isn't enough: a tunnel (ngrok, cloudflared) or a reverse proxy runs on this computer
    # too, and connects from 127.0.0.1 for a visitor anywhere. Most say who they connect for in a header, so every
    # address in such a header has to be this computer's as well. Headers can only make a visitor less local: one who
    # connects from elsewhere and sends `X-Forwarded-For: 127.0.0.1` stays remote.
    #
    # What passes on no address can't be told from a browser here: raw TCP (`ssh -R`, `ngrok tcp`), and a proxy that
    # isn't set to send X-Forwarded-For, such as nginx with only `proxy_pass`.
    module LocalVisitor
      # Headers in which proxies name the visitor's address, in the order they are looked at (the same as lyn-php's)
      ADDRESS_HEADERS = %w[x-forwarded-for x-real-ip cf-connecting-ip true-client-ip x-client-ip x-cluster-client-ip
                           fly-client-ip].freeze
      # (also X-Original-Forwarded-For, or two lines that a server has joined)
      ENDS_WITH_ADDRESS_HEADER = /(?:#{Regexp.union('forwarded-for', *ADDRESS_HEADERS).source})\z/

      module_function

      # peer: the address that connected (REMOTE_ADDR), never one from a header. Without one, nobody knows who it is
      def local?(peer, headers)
        loopback?(peer) && remote_header(headers).nil?
      end

      # The first header that says the request was made for someone elsewhere, as "Name: value", or nil
      def remote_header(headers)
        sent = headers.filter_map do |name, value|
          value = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub.strip
          [name.to_s.downcase.gsub(/[^a-z0-9]/, "-"), value] unless value.empty?
        end
        sent.sort_by!.with_index { |(name, _), i| [ADDRESS_HEADERS.index(name) || ADDRESS_HEADERS.length, i] }
        host = sent.assoc("host")&.last
        found = sent.find do |name, value|
          case name
          when "forwarded" then forwarded_for(value).any? { |hop| !local_hop?(hop) }
          # A tunnel that asks for localhost here tells the name the visitor used
          when "x-forwarded-host" then value.split(",").any? { |other| other_host?(other, host) }
          when ENDS_WITH_ADDRESS_HEADER then value.split(",").any? { |hop| !local_hop?(hop) }
          end
        end
        found && "#{found[0].split('-').map(&:capitalize).join('-')}: #{found[1][0, 100]}"
      end

      # For a refusal: which header told, when one did. Otherwise nothing.
      def reason(headers)
        header = remote_header(headers)
        return "" if header.nil?
        ". This request is from another computer, or came through a proxy or tunnel (#{header}): open it at localhost, " \
          "on the port `lynr serve` shows"
      end

      # Whether address is this computer's: 127.0.0.0/8 or ::1, also written ::ffff:127.0.0.1
      def loopback?(address)
        address = address.to_s.strip.downcase
        return true if address == "localhost"
        return false unless address.match?(/\A[0-9a-f:.]+\z/) # (no /8 and no %zone)
        ip = IPAddr.new(address)
        number = ip.to_i
        return number >> 24 == 127 if ip.ipv4?
        number == 1 || (number >> 32 == 0xffff && (number & 0xffffffff) >> 24 == 127)
      rescue IPAddr::Error
        false
      end

      # Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or [::1], with any port
      def local_host?(host)
        name = host_name(host)
        name.end_with?(".localhost") || loopback?(name) # ("localhost" too)
      end

      # The name in a Host header, lowercased, without its port or IPv6 brackets; "" when it names none
      def host_name(host)
        host = host.to_s.strip.downcase
        return host[/\A\[([^\]]+)\]/, 1].to_s if host.start_with?("[")
        host.count(":") == 1 ? host[/\A[^:]*/] : host
      end

      # The address of one hop: 192.0.2.1, 192.0.2.1:4711 or [2001:db8::1]:4711, each maybe in quotes. nil for anything
      # else ("unknown", "_hidden", two addresses): a quote the visitor left open can swallow what the proxy added
      def hop_address(hop)
        hop = hop.to_s.strip.sub(/\A"(.*)"\z/m, '\1').strip
        address = hop[/\A(?:\[([^\[\]]+)\]|([^:\[\]]+))(?::\d+)?\z/] ? $1 || $2 : hop
        address if address.match?(/\A[0-9a-fA-F:.]+\z/) && IPAddr.new(address)
      rescue IPAddr::Error
        nil
      end

      def local_hop?(hop)
        hop.delete("\"").strip.empty? || loopback?(hop_address(hop))
      end

      def other_host?(name, host)
        name = name.delete("\"").strip
        !name.empty? && !local_host?(name) && host_name(name) != host_name(host)
      end

      # The for= values of a Forwarded header (RFC 7239), each up to the next separator: what follows an address
      # (`for=127.0.0.1 203.0.113.9`, `for="127.0.0.1"x`) belongs to it and makes it unreadable
      def forwarded_for(value)
        value.scan(/(?:\A|[;,])\s*for\s*=\s*((?:"[^"]*")?[^;,]*)/i).flatten
      end

      private_class_method :local_hop?, :other_host?, :forwarded_for
    end
  end
end
