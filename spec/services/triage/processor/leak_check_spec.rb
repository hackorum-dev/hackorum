require "rails_helper"
require "tmpdir"
require "base64"

RSpec.describe Triage::Processor::LeakCheck do
  let(:dir) { Dir.mktmpdir("leak") }
  let(:secret) { "1//0gAbCdEfGhIjKlMnOpQrStUvWxYz-_0123456789+/=" }

  after { FileUtils.rm_rf(dir) }

  def file(name, body)
    File.join(dir, name).tap { |p| File.binwrite(p, body) }
  end

  it "finds the token in result.json and in a log" do
    map = { "clean" => file("a", "nothing"), "result.json" => file("r.json", %({"summary":"#{secret}"})),
            "logs/x.txt" => file("x", "xx #{secret} yy") }
    expect(described_class.hit(map.slice("clean", "logs/x.txt"), [ secret ])).to eq("logs/x.txt")
    expect(described_class.hit(map, [ secret ])).to eq("result.json")
  end

  it "returns the first name in the given order" do
    map = { "b" => file("b", secret), "a" => file("a", secret) }
    expect(described_class.hit(map, [ secret ])).to eq("b")
  end

  it "returns nil when absent" do
    expect(described_class.hit({ "a" => file("a", "hello" * 100) }, [ secret ])).to be_nil
  end

  it "ignores secrets shorter than 20 bytes" do
    short = "a" * 19
    expect(described_class.hit({ "a" => file("a", short) }, [ short, "", nil ])).to be_nil
    expect(described_class.hit({ "a" => file("a", "a" * 20) }, [ short, "a" * 20 ])).to eq("a")
  end

  it "reads nothing without a usable secret" do
    expect(described_class.hit({ "a" => File.join(dir, "missing") }, [])).to be_nil
    expect(described_class.hit({ "a" => File.join(dir, "missing") }, [ "short" ])).to be_nil
  end

  it "says whether there is a secret to look for" do
    expect(described_class.usable?([ secret ])).to be(true)
    expect(described_class.usable?([ "short", "", nil, "  #{"x" * 10}  " ])).to be(false)
    expect(described_class.usable?([])).to be(false)
  end

  it "finds base64, url-safe base64 and percent-encoded forms" do
    raw = "\xFB\xFF\xFEtoken-with~odd/chars+=ok".b
    [ Base64.strict_encode64(raw).delete("="), Base64.urlsafe_encode64(raw, padding: false),
      raw.gsub(/[^A-Za-z0-9]/n) { |c| format("%%%02X", c.ord) } ].each do |form|
      expect(described_class.hit({ "f" => file("f", "prefix #{form} suffix") }, [ raw ])).to eq("f")
    end
    expect(Base64.strict_encode64(raw)).to include("+")
    expect(Base64.urlsafe_encode64(raw)).to include("-").or include("_")
  end

  it "finds a secret split at every offset across a chunk border" do
    chunk = 64
    (0..secret.bytesize).each do |cut|
      body = ("z" * (chunk - cut)) + secret + ("y" * 50)
      path = file("s#{cut}", body)
      expect(described_class.hit({ "f" => path }, [ secret ], chunk: chunk)).to eq("f"), "offset #{cut}"
    end
  end

  it "finds an encoded secret across a border" do
    form = Base64.strict_encode64(secret).delete("=")
    (0..form.bytesize).each do |cut|
      path = file("e#{cut}", ("z" * (16 - cut % 16)) + form)
      expect(described_class.hit({ "f" => path }, [ secret ], chunk: 16)).to eq("f")
    end
  end

  it "does not find a secret that is not there with a tiny chunk" do
    path = file("n", secret[0, 30] + "Q" + secret[31..])
    expect(described_class.hit({ "f" => path }, [ secret ], chunk: 7)).to be_nil
  end

  it "counts a symlink as a hit" do
    target = file("t", "clean")
    link = File.join(dir, "l")
    File.symlink(target, link)
    expect(described_class.hit({ "l" => link }, [ secret ])).to eq("l")
  end

  it "counts a directory and a missing file as hits" do
    expect(described_class.hit({ "d" => dir }, [ secret ])).to eq("d")
    expect(described_class.hit({ "m" => File.join(dir, "nope") }, [ secret ])).to eq("m")
  end

  it "counts an unreadable file as a hit" do
    skip "root can read anything" if Process.uid.zero?
    path = file("locked", "clean")
    File.chmod(0o000, path)
    expect(described_class.hit({ "u" => path }, [ secret ])).to eq("u")
  end

  it "matches a secret with surrounding whitespace stripped" do
    expect(described_class.hit({ "f" => file("w", "a #{secret} b") }, [ "#{secret}\n", "  \t" ])).to eq("f")
    expect(described_class.hit({ "f" => file("w2", "a" * 25) }, [ "#{"a" * 15}\n\n\n\n\n\n" ])).to be_nil
  end

  context "with encoders" do
    let(:token) { "1//0g-Ab_Cd/Ef+Gh=Ij-KlMnOp_QrStUvWx" }

    it "finds URI.encode_www_form_component and ERB::Util.url_encode output" do
      [ URI.encode_www_form_component(token), ERB::Util.url_encode(token), CGI.escape(token) ].each do |form|
        expect(form).not_to eq(token)
        expect(described_class.hit({ "f" => file("p", "x=#{form}&y") }, [ token ])).to eq("f")
      end
    end

    def json_of(prefix)
      ("f" * prefix) + %({"refresh_token":"#{token}","x":1})
    end

    it "finds Base64 of the secret inside a JSON object at every alignment" do
      encoders = [ ->(d) { Base64.strict_encode64(d) }, ->(d) { Base64.urlsafe_encode64(d) }, ->(d) { Base64.encode64(d) } ]
      encoders.each do |enc|
        3.times do |prefix|
          path = file("j#{prefix}", "log: #{enc.(json_of(prefix))}\n")
          expect(described_class.hit({ "f" => path }, [ token ])).to eq("f"), "prefix #{prefix}"
        end
      end
    end

    it "finds hex, plain and wrapped at 60 columns" do
      hex = token.unpack1("H*")
      wrapped = hex.scan(/.{1,60}/).join("\n")
      [ hex, hex.upcase, wrapped ].each do |form|
        expect(described_class.hit({ "f" => file("h", form) }, [ token ])).to eq("f")
      end
    end

    it "finds a wrapped encoding across chunk borders" do
      text = Base64.encode64(token * 3)
      [ 3, 5, 16, 33, 61 ].each do |chunk|
        path = file("w#{chunk}", "pre\n#{text}post")
        expect(described_class.hit({ "f" => path }, [ token ], chunk: chunk)).to eq("f"), "chunk #{chunk}"
      end
    end

    it "does not hit on files without the secret" do
      noise = Random.new(7).bytes(1_048_576)
      forms = [ Base64.encode64("other " * 20), "ab" * 40, ERB::Util.url_encode("other-" * 10), noise ]
      forms.each do |body|
        expect(described_class.hit({ "f" => file("n", body) }, [ token ])).to be_nil
      end
      expect(described_class.hit({ "f" => file("n2", noise) }, [ token ], chunk: 4096)).to be_nil
    end
  end
end
