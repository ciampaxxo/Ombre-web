# encoding: utf-8
# Adattamenti di Ombre su Insubria per il browser (dopo zz-anil-web.rb)
module OmbreWeb
  class << self; attr_accessor :t0, :n, :fine, :ruby, :peggio, :rmax; end
  def self.ora; Process.clock_gettime(Process::CLOCK_REALTIME); end   # l'orologio monotono del motore avanza solo a ogni fotogramma
  self.t0 = ora; self.n = 0; self.ruby = 0.0; self.peggio = 0.0; self.rmax = 0.0
  def self.dillo(t); puts "[ombre-web] #{t}"; $stdout.flush; end
end
OmbreWeb.dillo "ruby #{RUBY_VERSION}"
# Schermo bloccato: dopo Graphics.freeze il motore non disegna finche' Graphics.transition non riesce, e lo script di
# Essentials nasconde i suoi errori ("rescue Exception"). Qui l'errore si scrive e, dopo 2,5 s senza disegnare, si sblocca.
module OmbreGuardia
  class << self; attr_accessor :fc, :da, :volte; end
  self.volte = 0
  def self.dove(l); (l || []).reject { |x| x.to_s =~ /Preload/ }.first(12).join(' < '); end
  def self.controlla(ora)
    n = Graphics.frame_count
    if n != self.fc || !self.da; self.fc = n; self.da = ora; return; end
    return if ora - self.da < 2.5 || self.volte >= 40
    self.volte += 1; self.da = ora
    OmbreWeb.dillo "GUASTO schermo bloccato (#{self.volte}) in #{dove(caller_locations(1))}" if self.volte <= 3
    begin
      Graphics.__ombre_transition(0)
      OmbreWeb.dillo "sblocco provato (#{self.volte})" if self.volte <= 3
    rescue Exception => e
      OmbreWeb.dillo "GUASTO sblocco non riuscito: #{e.class}: #{e.message[0, 300]}" if self.volte <= 3
    end
  end
end
module Graphics
  class << self
    alias __ombre_transition transition
    def transition(*a)
      __ombre_transition(*a)
    rescue Exception => e
      OmbreWeb.dillo "GUASTO dissolvenza #{a.inspect}: #{e.class}: #{e.message[0, 400]} | #{OmbreGuardia.dove(e.backtrace)} | da #{OmbreGuardia.dove(caller_locations(1))}"
      begin; __ombre_transition(0); OmbreWeb.dillo 'dissolvenza saltata, si continua'; rescue Exception; raise e; end
    end
  end
end
module Graphics
  class << self
    alias __ombre_update update
    def update(*a)
      i = OmbreWeb.ora
      if OmbreWeb.fine; d = i - OmbreWeb.fine; OmbreWeb.ruby += d; OmbreWeb.rmax = d if d > OmbreWeb.rmax; end
      r = __ombre_update(*a)
      f = OmbreWeb.ora
      if OmbreWeb.fine; d = f - OmbreWeb.fine; OmbreWeb.peggio = d if d > OmbreWeb.peggio; end
      OmbreWeb.fine = f; OmbreWeb.n += 1
      OmbreGuardia.controlla(f)
      if f - OmbreWeb.t0 >= 5
        s = f - OmbreWeb.t0
        OmbreWeb.dillo format('fps %.1f ruby %.1f ms (max %.0f) fotogramma peggiore %.0f ms %s mappa %s', OmbreWeb.n / s, OmbreWeb.ruby * 1000 / OmbreWeb.n, OmbreWeb.rmax * 1000, OmbreWeb.peggio * 1000, $scene ? $scene.class : '-', $game_map ? $game_map.map_id : '-')
        OmbreWeb.t0 = f; OmbreWeb.n = 0; OmbreWeb.ruby = OmbreWeb.peggio = OmbreWeb.rmax = 0.0
      end
      r
    end
  end
end

# Nel disco del browser i file non hanno data: l'ora di ogni salvataggio si scrive in un file accanto
module OmbreWeb
  def self.ora_salvataggio(path); File.binwrite(path + '.ora', Time.now.to_i.to_s); rescue StandardError; end
end
class << File
  alias __ombre_mtime mtime
  def mtime(f)
    t = (__ombre_mtime(f) rescue Time.at(0))
    return t if t.to_i > 86_400
    n = File.exist?("#{f}.ora") ? (File.binread("#{f}.ora").to_i rescue 0) : 0
    n > 0 ? Time.at(n) : t
  end
end
module Graphics
  class << self
    alias __ombre_aggancia update
    def update(*a)
      if !@ombre_agganciato && defined?(SaveData) && SaveData.respond_to?(:save_to_file)
        @ombre_agganciato = true
        SaveData.singleton_class.prepend(Module.new { def save_to_file(path); r = super; OmbreWeb.ora_salvataggio(path); r; end })
      end
      __ombre_aggancia(*a)
    end
  end
end

# (il motore web da' gia' l'ora locale del telefono, anche se la chiama UTC)
OmbreWeb.dillo "ora locale #{Time.now}"

# Nella versione web i brani MIDI sono gia' convertiti in ogg: i nomi con ".mid" si cercano senza estensione
module OmbreWeb
  def self.senza_mid(n); n.is_a?(String) ? n.sub(/\.midi?\z/i, '') : n; end
end
module Audio # (con alias e non con prepend: gli script del gioco fanno altri alias dopo, e i due insieme girano a vuoto)
  class << self
    alias __ombre_bgm_play bgm_play
    def bgm_play(n, *a); __ombre_bgm_play(OmbreWeb.senza_mid(n), *a); end
    alias __ombre_me_play me_play
    def me_play(n, *a); __ombre_me_play(OmbreWeb.senza_mid(n), *a); end
  end
end
module Graphics
  class << self
    alias __ombre_midi update
    def update(*a)
      if !@ombre_midi && FileTest.respond_to?(:audio_exist?)
        @ombre_midi = true
        FileTest.singleton_class.prepend(Module.new { def audio_exist?(n, *a); super(OmbreWeb.senza_mid(n), *a); end })
      end
      __ombre_midi(*a)
    end
  end
end
