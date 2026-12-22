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
      # (also X-Original-Forwarded-For and Fastly-Client-IP, or two lines that a server has joined)
      ENDS_WITH_ADDRESS_HEADER = /(?:forwarded-for|real-ip|connecting-ip|client-ip)\z/
      # One name=value pair of a Forwarded header (RFC 7239) with the separators before it, or only those at its end
      FORWARDED_PAIR = /\G[ \t;,]*(?:([\w!#$%&'*+.^`|~-]+)[ \t]*=[ \t]*("(?:[^"\\]|\\.)*"|[^\s;,"\\]+)[ \t]*(?=[;,]|\z)|\z)/

      module_function

      # peer: the address that connected (REMOTE_ADDR), never one from a header. Without one, nobody knows who it is
      def local?(peer, headers)
        loopback?(peer) && remote_header(headers).nil?
      end

      # The first header that says the request was made for someone elsewhere, as "Name: value", or nil
      def remote_header(headers)
        sent = headers.filter_map do |name, value|
          value = trim(value)
          [name.to_s.downcase.gsub(/[^a-z0-9]/, "-"), value] unless value.empty?
        end
        sent.sort_by!.with_index { |(name, _), i| [ADDRESS_HEADERS.index(name) || ADDRESS_HEADERS.length, i] }
        host = host_name(sent.assoc("host")&.last)
        found = sent.find do |name, value|
          case name
          when "forwarded" then forwarded_elsewhere?(value, host)
          # A tunnel that asks for localhost here tells the name the visitor used
          when "x-forwarded-host" then other_host?(value.split(","), host)
          when ENDS_WITH_ADDRESS_HEADER then remote_hop?(value.split(","))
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
        address = trim(address).downcase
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

      # The name in a Host header, lowercased, without its port or IPv6 brackets. "" when it is no name with maybe a
      # port: what is left of `localhost:80@evil.test` or `[::1].evil.test` names nothing
      def host_name(host)
        host = trim(host).downcase
        if (parts = host.match(/\A(?:\[([^\[\]]*)\](?::\d*)?|(.*:.*:.*))\z/m))
          address = parts[1] || parts[2] # (the second: an IPv6 address without brackets)
          return address.match?(/\A[0-9a-f:.]+\z/) && IPAddr.new(address).ipv6? ? address : ""
        end
        host[/\A([\w\-\u{80}-\u{10FFFF}][\w.\-\u{80}-\u{10FFFF}]*)(?::\d*)?\z/, 1].to_s
      rescue IPAddr::Error
        ""
      end

      # The address of one hop: 192.0.2.1, 192.0.2.1:4711 or [2001:db8::1]:4711, each maybe in quotes. nil for anything
      # else ("unknown", "_hidden", two addresses): a quote the visitor left open can swallow what the proxy added
      def hop_address(hop)
        hop = unquoted(hop)
        address = hop[/\A(?:\[([^\[\]]+)\]|([^:\[\]]+))(?::\d+)?\z/] ? $1 || $2 : hop
        address if address.match?(/\A[0-9a-fA-F:.]+\z/) && IPAddr.new(address)
      rescue IPAddr::Error
        nil
      end

      def remote_hop?(hops)
        hops.any? { |hop| !unquoted(hop).empty? && !loopback?(hop_address(hop)) }
      end

      # host: what the Host header names
      def other_host?(names, host)
        names.map { |name| unquoted(name) }.any? do |name|
          !name.empty? && !local_host?(name) && (host.empty? || host_name(name) != host)
        end
      end

      # Whether a Forwarded header names an address or host elsewhere, or isn't one. A visitor sends the first part of
      # it and the proxy adds the rest: `for=127.0.0.1 x`, or a quote left open, could hide what the proxy added
      def forwarded_elsewhere?(value, host)
        hops = []
        hosts = []
        at = 0
        while at < value.length
          pair = FORWARDED_PAIR.match(value, at)
          return true if pair.nil?
          given = unquoted(pair[2].to_s).gsub(/\\(.)/m, '\1')
          case pair[1].to_s.downcase
          when "for" then hops << (given.delete("\"").strip.empty? ? "unknown" : given)
          when "host" then hosts << given
          end
          at = pair.end(0)
        end
        remote_hop?(hops) || other_host?(hosts, host)
      end

      # Without the white space around it and one pair of quotes. A quote that has no other stays: that is no address
      def unquoted(value)
        trim(trim(value).sub(/\A"(.*)"\z/m, '\1'))
      end

      # As text, without spaces and tabs around it. (String#strip takes a NUL and line ends off too: those name nothing)
      def trim(value)
        value.to_s.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/\A[ \t]+|[ \t]+\z/, "")
      end

      private_class_method :remote_hop?, :other_host?, :forwarded_elsewhere?, :unquoted, :trim
    end
  end
end
