require "spec_helper"
require "kitchen"
require "kitchen/transport/sftp"

describe Kitchen::Transport::Sftp do
  subject(:transport) { described_class.new }

  it "is a subclass of Kitchen::Transport::Ssh" do
    expect(described_class.ancestors).to include(Kitchen::Transport::Ssh)
  end

  it "defines a default ruby_path config" do
    expect(transport[:ruby_path]).to eq("/opt/chef/embedded/bin/ruby")
  end

  describe "CHECKSUMS_PATH" do
    it "points at the bundled checksums.rb script" do
      expect(File).to exist(described_class::CHECKSUMS_PATH)
      expect(described_class::CHECKSUMS_PATH).to end_with("kitchen-sync/checksums.rb")
    end
  end

  describe "CHECKSUMS_REMOTE_PATH" do
    it "embeds the checksums script SHA1 in the remote path" do
      expect(described_class::CHECKSUMS_REMOTE_PATH).to match(%r{\A/tmp/checksums-[0-9a-f]{40}\.rb\z})
    end

    it "is frozen" do
      expect(described_class::CHECKSUMS_REMOTE_PATH).to be_frozen
    end
  end

  describe "MAX_TRANSFERS" do
    it "is a positive integer" do
      expect(described_class::MAX_TRANSFERS).to be_a(Integer)
      expect(described_class::MAX_TRANSFERS).to be > 0
    end
  end

  describe "upload" do
    let(:transport) { described_class.new(ruby_path: "/guest ruby/bin/ruby") }
    let(:connection) { transport.connection(hostname: "test.invalid", password: "private-value") }
    let(:sftp) { instance_double(Net::SFTP::Session) }
    let(:ssh) { instance_double(Net::SSH::Connection::Session, sftp: sftp) }
    let(:stat) { double("attributes", symlink?: false) }

    before do
      allow(Net::SSH).to receive(:start).and_return(ssh)
      allow(Kitchen.logger).to receive(:info)
    end

    it "creates a missing directory and uploads its contents without running the guest helper" do
      Dir.mktmpdir do |dir|
        target = File.join("/remote", File.basename(dir))
        missing = Net::SFTP::Response.new(nil, code: Net::SFTP::Response::FX_NO_SUCH_FILE)
        allow(sftp).to receive(:lstat!).with(target).and_raise(Net::SFTP::StatusException.new(missing))
        expect(sftp).to receive(:mkdir!).with(target)
        expect(sftp).to receive(:upload!).with(dir, target, requests: described_class::MAX_TRANSFERS)

        connection.upload(dir, "/remote")
        expect(Kitchen.logger).not_to have_received(:info).with(/private-value/)
      end
    end

    it "does not treat a failed permission check as a missing path" do
      denied = Net::SFTP::Response.new(nil, code: Net::SFTP::Response::FX_PERMISSION_DENIED)
      allow(sftp).to receive(:lstat!).and_raise(Net::SFTP::StatusException.new(denied))
      expect { connection.upload(__FILE__, "/remote") }.to raise_error(Net::SFTP::StatusException)
    end

    it "compares existing trees using the guest Ruby, purging stale files except in cache" do
      Dir.mktmpdir do |dir|
        files = File.join(dir, "files")
        cache = File.join(dir, "cache")
        FileUtils.mkdir_p([files, cache])
        File.write(File.join(files, "same"), "kept")
        File.write(File.join(files, "changed"), "new")
        allow(sftp).to receive(:lstat!).and_return(stat)
        allow(sftp).to receive(:loop).and_yield
        trees = {
          "/remote path/files" => { "/same" => Digest::SHA1.hexdigest("kept"), "/changed" => "old", "/stale" => "old" },
          "/remote path/cache" => { "/cached" => "old" },
        }
        expect(ssh).to receive(:exec!).twice do |command|
          ruby, script, path = Shellwords.split(command)
          expect([ruby, script]).to eq([transport[:ruby_path], described_class::CHECKSUMS_REMOTE_PATH])
          trees.fetch(path).to_json
        end
        done = double("completed transfer", active?: false)
        expect(sftp).to receive(:upload).with(File.join(files, "changed"), "/remote path/files/changed").and_return(done)
        expect(sftp).to receive(:remove).with("/remote path/files/stale").and_return(done)

        connection.upload([files, cache], "/remote path")
      end
    end
  end
end
