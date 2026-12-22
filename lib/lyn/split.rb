# frozen_string_literal: true

require "rbconfig"
require "securerandom"
require "socket"
require_relative "service"

module Lyn
  # `lynr serve --split`: one process for each `service "name"` of the app, on this machine, and the app itself in front
  # of them. A service that stops is started again; all of them stop with the app.
  class Split
    class Error < Lyn::Error; end
    EXE = File.expand_path("../../exe/lynr", __dir__)

    Node = Struct.new(:service, :port, :pid, :watcher, keyword_init: true) do
      def url
        "http://127.0.0.1:#{port}"
      end
    end

    # services: names; port: the first port to use (free ones when nil); args: more options for each process
    def initialize(target, services, replicas: 1, port: nil, args: [])
      @target = File.expand_path(target)
      @args = args
      @stopping = false
      # A secret of this run only, unless the app has one: nothing else on the machine can call the services
      @secret = ENV["LYN_SERVICE_SECRET"].to_s.empty? ? SecureRandom.hex(32) : ENV["LYN_SERVICE_SECRET"]
      ports = free_ports(services.length * replicas, port)
      @nodes = services.flat_map { |name| Array.new(replicas) { Node.new(service: name, port: ports.shift) } }
    end

    attr_reader :nodes, :secret

    def start(wait: 30)
      @nodes.each { |node| spawn_node(node) }
      @nodes.each { |node| await(node, Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait) }
      @nodes.each { |node| node.watcher = Thread.new { keep_running(node) } }
      @nodes.group_by(&:service).each { |name, nodes| Service.register(name, nodes.map(&:url), secret: @secret) }
      self
    rescue StandardError, Interrupt, SignalException
      stop
      raise
    end

    def stop
      @stopping = true
      @nodes.each { |node| node.watcher&.kill }
      running = @nodes.select(&:pid)
      running.each { |node| signal("TERM", node.pid) }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      running.each do |node|
        sleep 0.05 until (ended = reaped?(node.pid)) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        unless ended
          signal("KILL", node.pid)
          Process.wait(node.pid) rescue nil
        end
        node.pid = nil
      end
    end

    # In a service's process: ends it when the app that started it is gone (killed, so it couldn't stop its services)
    def self.follow_parent
      parent = ENV["LYN_SPLIT_PARENT"].to_i
      return unless parent.positive?
      Thread.new do
        sleep 1 while Process.ppid == parent
        exit!(0)
      end
    end

    private

    def spawn_node(node)
      env = { "LYN_SPLIT_ROLE" => node.service, "LYN_SERVICE_SECRET" => @secret, "LYN_SPLIT_PARENT" => Process.pid.to_s }
      node.pid = Process.spawn(env, RbConfig.ruby, EXE, "serve", @target, "--host=127.0.0.1", "--port=#{node.port}",
                               "--split=#{node.service}", *@args)
    end

    def await(node, deadline)
      loop do
        if reaped?(node.pid)
          node.pid = nil
          raise Error, "The #{node.service} service stopped while starting (its own message is above)"
        end
        begin
          TCPSocket.new("127.0.0.1", node.port).close
          return
        rescue SystemCallError
          raise Error, "The #{node.service} service doesn't answer on port #{node.port}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          sleep 0.05
        end
      end
    end

    def keep_running(node)
      loop do
        Process.wait(node.pid) rescue nil
        sleep 1
        break if @stopping
        warn "[lyn-ruby] the #{node.service} service stopped: starting it again"
        spawn_node(node)
      end
    end

    def reaped?(pid)
      !Process.wait(pid, Process::WNOHANG).nil?
    rescue Errno::ECHILD
      true
    end

    def signal(name, pid)
      Process.kill(name, pid)
    rescue Errno::ESRCH
      nil
    end

    def free_ports(count, first)
      return (first...(first + count)).to_a if first
      servers = Array.new(count) { TCPServer.new("127.0.0.1", 0) }
      servers.map { |s| s.addr[1] }
    ensure
      servers&.each(&:close)
    end
  end
end
