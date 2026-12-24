# encoding: utf-8
# zz-anil-web.rb — script de compatibilidad de Añil Web (precarga de mkxp-z).
#
# La página lo copia a <sistema>/mkxp-z/Scripts/Preload/ y lo activa con la opción del core
# "mkxp-z_preload-…". Corre ANTES de los scripts del juego y DESPUÉS de win32_wrap.rb (que viene
# con mkxp-z y ya imita parte de Win32API): por eso el nombre empieza con "zz-".
# No modifica ningún archivo del juego.
#
# Qué hace:
#   1. HTTPLite falso (en el navegador el motor no tiene red): falla como "sin conexión", y los
#      juegos (actualizador, modo online) lo atrapan con `rescue`. Más HTTPLite::JSON (JSON5).
#   2. Más funciones de Win32API que usan los juegos de Essentials (leer Game.ini, tamaño de
#      pantalla, cuadros de mensaje, conversión de texto, temporizadores…).
#   3. Mide los FPS reales (con el reloj real) y los escribe en el log cada 10 s ("[anil-web] FPS …"),
#      con cuánto tarda Ruby en cada cuadro; cada 1 s se los pasa a la página (barra de arriba).
#   4. Bibliotecas nativas que el Ruby web no trae (socket, io/wait, io/console): versiones falsas
#      para que los plugins online (p. ej. Cable Club) carguen; al conectarse fallan como "sin conexión".
#   5. Kernel.exit! → cierre normal (en el motor web exit! mata Ruby y deja la pantalla negra sin aviso).
#   6. Revisa los scripts y plugins del juego y anota en el log qué bibliotecas piden (require) y qué
#      funciones de Win32API usan que todavía no están imitadas (para corregir todo de una vez).
#   7. Seguimiento de la carga (script actual, excepciones, actividad) para encontrar dónde se traba.
#   8. System.uptime que no se congela dentro de un cuadro largo (si no, las esperas activas de
#      Essentials, como la del cartel de error, no terminan nunca y el juego queda colgado).
#   9. Marshal.load de un archivo lo lee entero de una vez (en la web cada lectura chica es una
#      operación lenta del disco del sitio; un archivo de datos grande tardaba 40 s en el iPhone).
#  11. Funciones que Ruby 3.2 quitó y los juegos todavía usan (en escritorio mkxp-z trae Ruby 3.1; la web,
#      3.3): File.exists?, Dir.exists?, taint, Fixnum… Añil se cerraba en el primer combate por File.exists?.
#  10. Ajustes para la web: los cuadros por segundo como en escritorio (mkxp.json), Graphics.scale
#      sin efecto (achicaba la imagen), y en Essentials: sin las opciones de tamaño de pantalla, VSync
#      y entrada de texto, y los textos (nombres, búsquedas) siempre con la grilla de letras.
#  12. Botones de la página en el mapa (B no abre el menú y mantenido corre; «Menú» lo abre, como en
#      Game Boy), opción «FPS (web)» (cuántos cuadros por segundo) y perfil del mapa en el log.
#  13. Tiles del mapa más rápidos: el mismo dibujo de Essentials v21.1, sin las llamadas al motor que no
#      cambian nada (releer el mapa quieto, mover en x y en y cuando solo cambió uno, volver a borrar).
#  14. Tirones: si entre dos cuadros pasan más de 100 ms, anota en el log en qué se fue el tiempo
#      (load_data, imágenes, preparar mapas y sprites, música, limpieza de memoria de Ruby…).
#  15. El Pokémon que te sigue no se queda atrás con el turbo: cuando el jugador da un paso entero en un
#      solo cuadro (corriendo con turbo pasa seguido en la web), recibe igual la orden de seguirlo.
#  16. LABORATORIO (anil-web-lab): optimizaciones con interruptor (la página agrega AnilWebLab::OPTS arriba):
#      gc  = limpieza de memoria de RPG::Cache.clear (cambio de mapa, antes de combatir) completa o repartida;
#      img = caché de imágenes ya leídas (Bitmap.new de "Graphics/…" la segunda vez es una copia en la GPU).
#  17. La partida no puede quedar cortada si la página se cierra justo mientras se guarda: se escribe de una vez
#      y primero en una copia («Partida 1.rxdata.copia»), que se usa si la otra quedó por la mitad.

module AnilWeb
  VERSION = "18"
  @logged = {}

  def self.log(msg)
    $stdout.puts("[anil-web] #{msg}")
    $stdout.flush rescue nil
  end

  # Escribe el mensaje una sola vez (para no llenar el log con llamadas repetidas)
  def self.log_once(key, msg)
    return if @logged[key]
    @logged[key] = true
    log(msg)
  end

  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  rescue StandardError
    Time.now.to_f
  end

  START = now

  # Reloj de pared (real). OJO: en el motor web el reloj monotónico (Process.clock_gettime,
  # System.uptime) solo avanza entre cuadros: dentro de una carga larga sin Graphics.update queda
  # congelado. Para medir duraciones y para GetTickCount se usa este.
  def self.wall
    Process.clock_gettime(Process::CLOCK_REALTIME)
  rescue StandardError
    Time.now.to_f
  end

  START_WALL = wall

  def self.screen_size
    [Graphics.width, Graphics.height]
  rescue StandardError
    [512, 384]
  end

  # Lee una clave de un .ini (por defecto Game.ini del juego), sin distinguir mayúsculas.
  def self.ini_value(section, key, file = nil)
    file = "Game.ini" if file.nil? || file.to_s.empty? || file.to_s =~ /(^|[\\\/])game\.ini\z/i
    path = file.to_s.tr("\\", "/").sub(/\A\.\//, "")
    text = File.open(path, "rb") { |f| f.read } rescue (return nil)
    text = text.force_encoding("UTF-8")
    current = nil
    text.each_line do |line|
      line = line.strip
      if line =~ /\A\[(.+)\]\z/
        current = $1.strip.downcase
      elsif current == section.to_s.downcase && line =~ /\A([^=]+)=(.*)\z/ && $1.strip.downcase == key.to_s.downcase
        return $2.strip
      end
    end
    nil
  end

  # Copia bytes a un buffer de Win32API (String mutable que el juego pasó como argumento)
  def self.fill(buf, bytes)
    return 0 unless buf.is_a?(String)
    n = [bytes.bytesize, buf.bytesize].min
    i = 0
    bytes.each_byte do |b|
      break if i >= n
      buf.setbyte(i, b)
      i += 1
    end
    n
  end
end

AnilWeb.log("compatibilidad v#{AnilWeb::VERSION} cargada · Ruby #{RUBY_VERSION}")

# ---------------------------------------------------------------------------------------------
# 1. HTTPLite falso (sin red) + HTTPLite::JSON
#    En escritorio, HTTPLite sin conexión lanza MKXPError (que NO es StandardError). Los juegos lo
#    atrapan de varias formas: `rescue MKXPError`, `rescue => e` o `… rescue ""`. El error de acá
#    (AnilWeb::NoNetworkError) es un RuntimeError y además `rescue MKXPError` también lo atrapa,
#    así sirve para las tres.
#    HTTPLite::JSON existe en escritorio (JSON5: admite comentarios y comas de más); las Opciones de
#    Añil lo usan para leer mkxp.json. Se agrega ParserError (escritorio no lo tiene, pero hay
#    juegos que lo nombran en un `rescue`).
# ---------------------------------------------------------------------------------------------
module AnilWeb
  class NoNetworkError < RuntimeError; end
end

if defined?(MKXPError)
  class << MKXPError
    def ===(other)
      super || other.is_a?(AnilWeb::NoNetworkError)
    end
  end
end

unless defined?(HTTPLite)
  module HTTPLite
    def self.anil_no_network(url)
      AnilWeb.log_once("http:#{url.to_s[0, 120]}", "sin red en la versión web: se ignora #{url.to_s[0, 120]}")
      raise AnilWeb::NoNetworkError, "Sin conexión (versión web)"
    end

    def self.get(url, *_args)
      anil_no_network(url)
    end

    def self.post(url, *_args)
      anil_no_network(url)
    end

    def self.post_body(url, *_args)
      anil_no_network(url)
    end
  end
end

if defined?(HTTPLite) && !HTTPLite.const_defined?(:JSON, false)
  module HTTPLite
    module JSON
      class ParserError < AnilWeb::NoNetworkError; end

      # Lector de JSON5 chico (sin bibliotecas: no define ::JSON ni cambia nada del juego)
      class Reader
        # Trabaja con bytes (los caracteres de JSON son ASCII; los de UTF-8 nunca se confunden con
        # ellos) para que leer por posición sea instantáneo también con acentos.
        def initialize(text)
          @s = text.to_s.b
          @i = @s.start_with?("\xEF\xBB\xBF".b) ? 3 : 0
        end

        def run
          v = value
          skip
          fail_at("sobra texto") if @i < @s.size
          v
        end

        private

        def fail_at(msg)
          raise ParserError, "Failed to parse JSON: #{msg} (posición #{@i})"
        end

        def skip
          loop do
            c = @s[@i]
            if c == " " || c == "\n" || c == "\r" || c == "\t" || c == "\f" || c == "\v"
              @i += 1
            elsif c == "/" && @s[@i + 1] == "/"
              j = @s.index("\n", @i)
              @i = j ? j + 1 : @s.size
            elsif c == "/" && @s[@i + 1] == "*"
              j = @s.index("*/", @i + 2)
              fail_at("comentario sin cerrar") unless j
              @i = j + 2
            else
              break
            end
          end
        end

        def value
          skip
          c = @s[@i]
          case c
          when "{" then object
          when "[" then array
          when "\"", "'" then string
          when nil then fail_at("falta un valor")
          else word
          end
        end

        def object
          @i += 1
          h = {}
          loop do
            skip
            if @s[@i] == "}"
              @i += 1
              return h
            end
            if @s[@i] == ","
              # coma de más («,,»): la opción VSync de Añil la deja al reescribir mkxp.json; se ignora
              @i += 1
              next
            end
            k = (@s[@i] == "\"" || @s[@i] == "'") ? string : ident
            skip
            fail_at("falta ':'") unless @s[@i] == ":"
            @i += 1
            h[k] = value
            skip
            if @s[@i] == ","
              @i += 1
            elsif @s[@i] == "}"
              @i += 1
              return h
            else
              fail_at("falta ',' o '}'")
            end
          end
        end

        def array
          @i += 1
          a = []
          loop do
            skip
            if @s[@i] == "]"
              @i += 1
              return a
            end
            a << value
            skip
            if @s[@i] == ","
              @i += 1
            elsif @s[@i] == "]"
              @i += 1
              return a
            else
              fail_at("falta ',' o ']'")
            end
          end
        end

        ESCAPES = { "b" => "\b", "f" => "\f", "n" => "\n", "r" => "\r", "t" => "\t", "v" => "\v", "0" => "\0" }.freeze

        def string
          q = @s[@i]
          @i += 1
          out = "".b
          loop do
            c = @s[@i]
            fail_at("texto sin cerrar") if c.nil?
            @i += 1
            if c == q
              return out.force_encoding(Encoding::UTF_8)
            elsif c == "\\"
              e = @s[@i]
              @i += 1
              if e == "u"
                cp = @s[@i, 4].to_i(16)
                @i += 4
                if cp.between?(0xD800, 0xDBFF) && @s[@i, 2] == "\\u"
                  lo = @s[@i + 2, 4].to_i(16)
                  if lo.between?(0xDC00, 0xDFFF)
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                    @i += 6
                  end
                end
                out << (cp.between?(0xD800, 0xDFFF) ? 0xFFFD : cp).chr(Encoding::UTF_8).b
              elsif e == "\n"
                nil # línea continuada (JSON5)
              elsif e == "\r"
                @i += 1 if @s[@i] == "\n"
              else
                out << (ESCAPES[e] || e.to_s)
              end
            else
              out << c
            end
          end
        end

        def ident
          m = /\G[A-Za-z_$][\w$]*/n.match(@s, @i)
          fail_at("clave inválida") unless m
          @i = m.end(0)
          m[0].force_encoding(Encoding::UTF_8)
        end

        def word
          m = /\G(?:true|false|null|[+-]?(?:Infinity|NaN)|[+-]?0[xX]\h+|[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)/n.match(@s, @i)
          fail_at("valor inválido") unless m
          @i = m.end(0)
          t = m[0]
          case t
          when "true" then true
          when "false" then false
          when "null" then nil
          when /Infinity/ then t.start_with?("-") ? -Float::INFINITY : Float::INFINITY
          when /NaN/ then Float::NAN
          when /0[xX]/ then t.sub(/\A\+/, "").to_i(16)
          when /[.eE]/ then t.to_f
          else t.to_i
          end
        end
      end

      def self.parse(text)
        Reader.new(text).run
      end

      def self.stringify(obj, depth = 0)
        pad = "  " * (depth + 1)
        case obj
        when Hash
          return "{}" if obj.empty?
          "{\n" + obj.map { |k, v| "#{pad}#{k.to_s.inspect}: #{stringify(v, depth + 1)}" }.join(",\n") + "\n#{'  ' * depth}}"
        when Array
          return "[]" if obj.empty?
          "[\n" + obj.map { |v| pad + stringify(v, depth + 1) }.join(",\n") + "\n#{'  ' * depth}]"
        when String, Symbol then obj.to_s.encode("UTF-8").inspect
        when nil then "null"
        when true, false, Numeric then obj.to_s
        else obj.to_s.inspect
        end
      end
    end
  end
end

# ---------------------------------------------------------------------------------------------
# 2. Win32API extra (se suman a las de win32_wrap.rb)
#    win32_wrap busca Win32API_Impl::<Dll>::<Funcion> (primera letra en mayúscula, sin ".dll")
#    y llama a #call(args). Lo que no está imitado devuelve 0 y se anota una vez en el log.
# ---------------------------------------------------------------------------------------------
if defined?(Win32API_Impl)
  module Win32API_Impl
    WINDOW_HANDLE = 42 # el mismo "hwnd" que usa win32_wrap.rb (FindWindowA / GetClientRect)

    module Kernel32
      # GetPrivateProfileString(seccion, clave, defecto, buffer, tamaño, archivo)
      class GetPrivateProfileString
        def call(args)
          section, key, default, buf, size, file = args
          value = AnilWeb.ini_value(section, key, file)
          value = default.to_s if value.nil?
          AnilWeb.log_once("ini:#{section}:#{key}", "GetPrivateProfileString [#{section}] #{key} = #{value.inspect}")
          max = [size.to_i - 1, 0].max
          bytes = value.to_s.b[0, max]
          n = AnilWeb.fill(buf, bytes + "\0")
          [n - 1, 0].max
        end
      end
      GetPrivateProfileStringA = GetPrivateProfileString

      class GetPrivateProfileStringW < GetPrivateProfileString
        def call(args)
          section, key, default, buf, size, file = args
          dec = ->(s) { s.is_a?(String) ? s.dup.force_encoding("UTF-16LE").encode("UTF-8").sub(/\0.*\z/m, "") : s.to_s rescue s.to_s }
          value = AnilWeb.ini_value(dec.(section), dec.(key), dec.(file))
          value = dec.(default) if value.nil?
          wide = (value.to_s[0, [size.to_i - 1, 0].max] + "\0").encode("UTF-16LE").b
          (AnilWeb.fill(buf, wide) / 2) - 1
        end
      end

      class WritePrivateProfileString
        def call(_args)
          1 # se ignora (no se modifica Game.ini)
        end
      end
      WritePrivateProfileStringA = WritePrivateProfileString
      WritePrivateProfileStringW = WritePrivateProfileString

      class GetTickCount
        def call(_args)
          ((AnilWeb.wall - AnilWeb::START_WALL) * 1000).to_i & 0xFFFFFFFF
        end
      end

      class QueryPerformanceFrequency
        def call(args)
          AnilWeb.fill(args[0], [1_000_000].pack("q<"))
          1
        end
      end

      class QueryPerformanceCounter
        def call(args)
          AnilWeb.fill(args[0], [((AnilWeb.wall - AnilWeb::START_WALL) * 1_000_000).to_i].pack("q<"))
          1
        end
      end

      class Sleep
        def call(_args)
          0 # no bloquear el hilo del motor
        end
      end

      class GetUserDefaultLangID
        def call(_args)
          0x2C0A # español (Argentina)
        end
      end
      GetSystemDefaultLangID = GetUserDefaultLangID
      GetUserDefaultUILanguage = GetUserDefaultLangID
      GetSystemDefaultUILanguage = GetUserDefaultLangID
      GetUserDefaultLCID = GetUserDefaultLangID

      class GetCurrentThreadId
        def call(_args)
          1
        end
      end
      GetCurrentProcessId = GetCurrentThreadId

      # MultiByteToWideChar(página, flags, origen, largo, destino, tamaño): UTF-8 → UTF-16
      class MultiByteToWideChar
        def call(args)
          _cp, _flags, src, len, dst, dst_size = args
          s = src.to_s.b
          s = s[0, len] if len.to_i >= 0
          s = s.sub(/\0.*\z/m, "\0") if len.to_i < 0
          s += "\0" if len.to_i < 0 && !s.end_with?("\0")
          wide = s.force_encoding("UTF-8").encode("UTF-16LE", invalid: :replace, undef: :replace).b
          return wide.bytesize / 2 if dst_size.to_i == 0
          AnilWeb.fill(dst, wide[0, dst_size.to_i * 2]) / 2
        end
      end

      # WideCharToMultiByte(página, flags, origen, largo, destino, tamaño, …): UTF-16 → UTF-8
      class WideCharToMultiByte
        def call(args)
          _cp, _flags, src, len, dst, dst_size = args
          w = src.to_s.b
          if len.to_i >= 0
            w = w[0, len.to_i * 2]
          else
            idx = (0...(w.bytesize / 2)).find { |i| w.getbyte(2 * i) == 0 && w.getbyte(2 * i + 1) == 0 }
            w = w[0, (idx ? idx + 1 : w.bytesize / 2) * 2]
          end
          utf8 = w.force_encoding("UTF-16LE").encode("UTF-8", invalid: :replace, undef: :replace).b
          return utf8.bytesize if dst_size.to_i == 0
          AnilWeb.fill(dst, utf8[0, dst_size.to_i])
        end
      end
    end

    module User32
      # GetSystemMetrics: 0/1 = ancho/alto de la pantalla; 16/17 = área de la ventana
      class GetSystemMetrics
        def call(args)
          w, h = AnilWeb.screen_size
          case args[0].to_i
          when 0, 16, 78 then w
          when 1, 17, 79 then h
          else 0
          end
        end
      end

      class MessageBox
        def call(args)
          dec = ->(s) { s.is_a?(String) ? s.dup.force_encoding(self.class.name.end_with?("W") ? "UTF-16LE" : "UTF-8").encode("UTF-8", invalid: :replace, undef: :replace).sub(/\0.*\z/m, "") : s.to_s }
          AnilWeb.log("MessageBox «#{dec.(args[2])}»: #{dec.(args[1])}")
          1 # IDOK
        end
      end
      MessageBoxA = MessageBox
      class MessageBoxW < MessageBox; end

      class GetForegroundWindow
        def call(_args)
          WINDOW_HANDLE
        end
      end
      GetActiveWindow = GetForegroundWindow
      GetFocus = GetForegroundWindow
      GetDesktopWindow = GetForegroundWindow

      class FindWindow
        def call(_args)
          WINDOW_HANDLE
        end
      end
      FindWindowW = FindWindow
      FindWindowEx = FindWindow
      FindWindowExA = FindWindow

      class GetWindowRect
        def call(args)
          w, h = AnilWeb.screen_size
          AnilWeb.fill(args[1], [0, 0, w, h].pack("l4"))
          1
        end
      end

      # Mover/cambiar el tamaño/título de la ventana: no aplica en el navegador
      class Noop1
        def call(_args)
          1
        end
      end
      SetWindowPos = Noop1
      MoveWindow = Noop1
      SetWindowText = Noop1
      SetWindowTextA = Noop1
      SetWindowTextW = Noop1
      ShowWindow = Noop1
      UpdateWindow = Noop1
      SetForegroundWindow = Noop1
      SetCursorPos = Noop1
      ClipCursor = Noop1
      SetWindowLong = Noop1
      SetWindowLongA = Noop1
      GetWindowLong = Noop1
      GetWindowLongA = Noop1

      class GetKeyboardLayout
        def call(_args)
          0x2C0A
        end
      end
    end

    module Advapi32
      # GetUserName(buffer, puntero_al_tamaño)
      class GetUserName
        def call(args)
          name = (System.user_name rescue "Jugador").to_s
          name = "Jugador" if name.empty?
          AnilWeb.fill(args[0], name.b + "\0")
          AnilWeb.fill(args[1], [name.bytesize + 1].pack("L<")) if args[1].is_a?(String)
          1
        end
      end
      GetUserNameA = GetUserName
    end

    module Shell32
      # Abrir una página web / carpeta: se anota en el log
      class ShellExecute
        def call(args)
          AnilWeb.log("ShellExecute ignorado: #{args[2].to_s.sub(/\0.*\z/m, "")[0, 120]}")
          42 # > 32 = "éxito"
        end
      end
      ShellExecuteA = ShellExecute
      ShellExecuteW = ShellExecute
    end
  end
else
  AnilWeb.log("aviso: win32_wrap.rb no está activo (Win32API sin imitar)")
end

# ---------------------------------------------------------------------------------------------
# 3. FPS reales (log cada 10 s; página cada 1 s)
#    Se mide con el reloj real: el del motor no avanza dentro de un cuadro. Por cada Graphics.update:
#    - Ruby: tiempo desde que terminó el update anterior (lo que tarda el juego en armar el cuadro);
#    - motor: tiempo dentro del update (esperando al siguiente cuadro de RetroArch y dibujando);
#    - cuadros: los que el motor dibujó de verdad (Graphics.frame_count; también cuenta transiciones);
#    - sin cuadro: updates que vuelven sin dibujar (entre Graphics.freeze y transition).
# ---------------------------------------------------------------------------------------------
module AnilWeb
  PERF_LOG_EVERY = 10.0 # s reales entre líneas "FPS" del log
  PERF_SHOW_EVERY = 1.0 # s reales entre avisos a la página ("»p", no se guardan en el log)
  LONG_FRAME = 0.1      # s: un cuadro más largo que esto es un tirón
  HAS_FRAME_COUNT = Graphics.respond_to?(:frame_count)
  @pf = nil
  @up_calls = 0 # llamadas a System.uptime (las cuenta la sección 8)

  @gu = 0 # cantidad de Graphics.update (el perfil del mapa descarta lo que abarca más de un cuadro)

  def self.gu
    @gu
  end

  def self.perf_reset(t, fc)
    fr = (Graphics.frame_rate rescue 60).to_f
    @pf = { t0: t, frames: 0, calls: 0, ruby: 0.0, ruby_max: 0.0, eng: 0.0, long: 0, nodraw: 0, double: 0,
            double_gap: 1.5 / (fr > 0 ? fr : 60), up0: @up_calls, st0: t, sframes: 0, last: nil, fc_last: fc,
            gc0: GC.count, gcm0: (GC.stat(:major_gc_count) rescue 0) }
  end

  # Dónde está el jugador (para el log de FPS y de tirones): « · mapa 2 «Pueblo»» (vacío fuera del mapa)
  def self.map_tag(sep = " ·")
    return "" unless $game_map && $game_map.respond_to?(:map_id) && $game_map.map_id.to_i > 0
    id = $game_map.map_id
    nm = ($game_map.respond_to?(:name) ? $game_map.name.to_s : "") rescue ""
    nm.empty? ? "#{sep} mapa #{id}" : "#{sep} mapa #{id} «#{short(nm, 30)}»"
  rescue StandardError
    ""
  end

  # t1/t2: reloj real antes y después del update; fc1/fc2: Graphics.frame_count antes y después
  def self.perf_frame(t1, t2, fc1, fc2, tr = 0.0)
    @gu += 1
    pf = @pf
    return perf_reset(t2, fc2) unless pf
    # Cuadros dibujados: dentro del update (0 o 1) + entre updates (transiciones, Graphics.wait). Si el
    # juego cambia Graphics.frame_count (Essentials lo hace al cargar la partida) el salto no cuenta.
    drawn = (fc2 - fc1).clamp(0, 2)
    between = fc1 - pf[:fc_last]
    drawn += between if between > 0 && between <= (t1 - (pf[:last] || t1)) * 130 + 1
    pf[:fc_last] = fc2
    pf[:frames] += drawn
    pf[:sframes] += drawn
    if (last = pf[:last])
      ruby = t1 - last - tr
      pf[:ruby] += ruby
      pf[:ruby_max] = ruby if ruby > pf[:ruby_max]
      gap = t2 - last - tr
      pf[:long] += 1 if gap > LONG_FRAME
      pf[:double] += 1 if gap > pf[:double_gap] # (tardó 2 refrescos de pantalla o más)
    end
    pf[:eng] += t2 - t1
    pf[:calls] += 1
    pf[:nodraw] += 1 if fc1 == fc2
    pf[:last] = t2
    if t2 - pf[:st0] >= PERF_SHOW_EVERY
      fps = pf[:sframes] / (t2 - pf[:st0])
      $stdout.puts(format("[anil-web] »p %.1f %d", fps, (Graphics.frame_rate rescue 0)))
      $stdout.flush rescue nil
      pf[:st0] = t2
      pf[:sframes] = 0
    end
    dt = t2 - pf[:t0]
    return if dt < PERF_LOG_EVERY
    n = [pf[:calls], 1].max
    log(format("FPS %.1f (objetivo %d) · Ruby %.1f ms por cuadro (máx %.0f) · motor %.1f ms · cuadros dobles %d%% · " \
               "tirones (>%d ms) %d · System.uptime %d por cuadro · GC %d (completas %d)%s",
               pf[:frames] / dt, (Graphics.frame_rate rescue 0), pf[:ruby] * 1000 / n, pf[:ruby_max] * 1000,
               pf[:eng] * 1000 / n, (100.0 * pf[:double] / n).round, (LONG_FRAME * 1000).round, pf[:long],
               (@up_calls - pf[:up0]) / n, GC.count - pf[:gc0], (GC.stat(:major_gc_count) rescue 0) - pf[:gcm0],
               pf[:nodraw] > 0 ? " · updates sin cuadro #{pf[:nodraw]}" : "") + map_tag)
    map_profile_flush if respond_to?(:map_profile_flush)
    lab_flush if respond_to?(:lab_flush)
    last = pf[:last]
    perf_reset(t2, fc2)
    @pf[:last] = last
  rescue StandardError
    nil
  end
end

# Graphics.transition del motor web dibuja sus cuadros (un fundido de 24 cuadros = 0,4 s) sin sumar a
# Graphics.frame_count: sin descontarla, cada puerta se anotaba como un "tirón" de 0,4-0,8 s sin causa.
module AnilWeb
  @trans_t = 0.0
  @trans_cum = 0.0 # total desde el arranque (para descontar las transiciones de adentro de un método medido)
  class << self
    attr_reader :trans_cum
  end

  def self.trans_add(dt)
    @trans_t += dt
    @trans_cum += dt
  end

  def self.trans_take
    t = @trans_t
    @trans_t = 0.0
    t
  end
end

module Graphics
  class << self
    if method_defined?(:transition) && !method_defined?(:anil_web_transition)
      alias_method(:anil_web_transition, :transition)

      def transition(*args)
        t = AnilWeb.wall
        begin
          anil_web_transition(*args)
        ensure
          AnilWeb.trans_add(AnilWeb.wall - t)
        end
      end
    end
  end
end

module Graphics
  class << self
    alias_method(:anil_web_update, :update) unless method_defined?(:anil_web_update)

    def update(*args)
      unless @anil_first
        @anil_first = true
        AnilWeb.first_frame
      end
      t1 = AnilWeb.wall
      fc1 = AnilWeb::HAS_FRAME_COUNT ? frame_count : 0
      r = anil_web_update(*args)
      t2 = AnilWeb.wall
      fc2 = AnilWeb::HAS_FRAME_COUNT ? frame_count : 1
      tr = AnilWeb.trans_take
      AnilWeb.perf_frame(t1, t2, fc1, fc2, tr)
      AnilWeb.lf_end(t1, t2, fc1, fc2, tr)
      AnilWeb.adjust_game_tick
      r
    end
  end
end

# ---------------------------------------------------------------------------------------------
# 4. Bibliotecas nativas que faltan en el Ruby web (versiones falsas, sin red)
#    Ruby de mkxp-z para WebAssembly no incluye socket, openssl, io/wait, io/console, fiddle…
#    `require` de las que tienen versión falsa la carga; si falta otra, se anota en el log.
# ---------------------------------------------------------------------------------------------
module AnilWeb
  NO_NET = "Sin conexión (versión web: el navegador no permite conexiones directas)"
  STUBS = %w[socket io/wait io/nonblock io/console].freeze
  @stubs_loaded = {}

  def self.net_error
    defined?(Errno::ECONNREFUSED) ? Errno::ECONNREFUSED.new(NO_NET) : RuntimeError.new(NO_NET)
  end

  def self.stub_name(name)
    n = name.to_s.sub(/\.(so|rb|bundle)\z/, "")
    STUBS.include?(n) ? n : nil
  end

  # Carga la versión falsa (una sola vez). Devuelve true la primera vez, como `require`.
  def self.load_stub(name)
    return false if @stubs_loaded[name]
    @stubs_loaded[name] = true
    case name
    when "socket"
      eval(SOCKET_STUB, TOPLEVEL_BINDING, "anil-web socket falso")
      log("require \"socket\": versión falsa sin red (el modo online no funciona en la web)")
    when "io/wait", "io/nonblock"
      IO.class_eval do
        def ready?; false; end unless method_defined?(:ready?)
        def nread; 0; end unless method_defined?(:nread)
        def nonblock?; false; end unless method_defined?(:nonblock?)
        def nonblock=(v); v; end unless method_defined?(:nonblock=)
        def nonblock(*); block_given? ? yield(self) : self; end unless method_defined?(:nonblock)
      end
      log_once("stub:#{name}", "require \"#{name}\": versión falsa")
    when "io/console"
      IO.class_eval do
        def winsize; [24, 80]; end unless method_defined?(:winsize)
        def raw(*); yield self; end unless method_defined?(:raw)
        def noecho(*); yield self; end unless method_defined?(:noecho)
        def getch(*); nil; end unless method_defined?(:getch)
      end
      IO.define_singleton_method(:console) { |*| nil } unless IO.respond_to?(:console)
      log_once("stub:#{name}", "require \"#{name}\": versión falsa")
    end
    true
  end

  SOCKET_STUB = <<~'RUBY'
    class SocketError < StandardError; end unless defined?(SocketError)
    class BasicSocket < IO
      def self.do_not_reverse_lookup; true; end
      def self.do_not_reverse_lookup=(v); v; end
      def initialize(*)
        AnilWeb.log_once("sock:connect", "conexión a internet pedida por el juego: no disponible en la web")
        raise AnilWeb.net_error
      end
    end
    class IPSocket < BasicSocket
      def self.getaddress(*); raise SocketError, AnilWeb::NO_NET; end
    end
    class TCPSocket < IPSocket
      def self.gethostbyname(*); raise SocketError, AnilWeb::NO_NET; end
    end
    class TCPServer < TCPSocket; end
    class UDPSocket < IPSocket; end
    class UNIXSocket < BasicSocket; end
    class UNIXServer < UNIXSocket; end
    class Socket < BasicSocket
      module Constants
        AF_UNSPEC = 0; AF_INET = 2; AF_INET6 = 10; PF_UNSPEC = 0; PF_INET = 2; PF_INET6 = 10
        SOCK_STREAM = 1; SOCK_DGRAM = 2; IPPROTO_IP = 0; IPPROTO_TCP = 6; IPPROTO_UDP = 17
        SOL_SOCKET = 1; SO_REUSEADDR = 2; SO_KEEPALIVE = 9; SO_LINGER = 13; SO_SNDBUF = 7; SO_RCVBUF = 8
        TCP_NODELAY = 1; MSG_PEEK = 2; MSG_DONTWAIT = 64; INADDR_ANY = 0; AI_PASSIVE = 1
        SHUT_RD = 0; SHUT_WR = 1; SHUT_RDWR = 2
      end
      include Constants
      def self.const_missing(name)
        AnilWeb.log_once("sock:#{name}", "socket falso: Socket::#{name} no existe, se usa 0")
        0
      end
      def self.gethostname; "iphone"; end
      def self.ip_address_list; []; end
      def self.getifaddrs; []; end
      def self.getaddrinfo(*); raise SocketError, AnilWeb::NO_NET; end
      def self.tcp(*); raise AnilWeb.net_error; end
      def self.udp_server_sockets(*); raise AnilWeb.net_error; end
      def self.tcp_server_sockets(*); raise AnilWeb.net_error; end
    end
    class Addrinfo
      def self.tcp(*); raise SocketError, AnilWeb::NO_NET; end
      def self.udp(*); raise SocketError, AnilWeb::NO_NET; end
      def self.getaddrinfo(*); raise SocketError, AnilWeb::NO_NET; end
      def self.foreach(*); raise SocketError, AnilWeb::NO_NET; end
    end
  RUBY
end

module Kernel
  alias_method(:anil_web_require, :require) unless method_defined?(:anil_web_require) || private_method_defined?(:anil_web_require)

  def require(name)
    stub = AnilWeb.stub_name(name)
    return AnilWeb.load_stub(stub) if stub
    begin
      anil_web_require(name)
    rescue LoadError => e
      AnilWeb.log_once("req:#{name}", "falta la biblioteca \"#{name}\" en el Ruby web (#{e.message})")
      raise
    end
  end
  private :require
end

# ---------------------------------------------------------------------------------------------
# 5. Kernel.exit! → cierre normal
#    En el motor web, exit! termina Ruby de golpe y el motor se cae sin escribir nada (pantalla
#    negra). Essentials lo usa después de mostrar un error de plugin. Con `exit` el juego se cierra
#    "bien": el motor escribe "Game exited" y la página avisa.
# ---------------------------------------------------------------------------------------------
module Kernel
  def self.exit!(status = false)
    AnilWeb.log("el juego llamó a Kernel.exit!(#{status.inspect}): se cierra el juego")
    exit(status)
  end

  def exit!(status = false)
    Kernel.exit!(status)
  end
  private :exit!
end

# ---------------------------------------------------------------------------------------------
# 5b. Kernel#caller con argumentos
#    El motor web reemplaza `caller` por una versión que NO acepta argumentos (la de escritorio sí
#    los acepta). Plugins como Cable Club hacen `caller(1, 1)` y fallarían con ArgumentError.
#    Sin argumentos devuelve lo mismo que la versión del motor; con argumentos, lo que da Ruby.
# ---------------------------------------------------------------------------------------------
if Kernel.respond_to?(:_mkxp_kernel_caller_alias, true) &&
   (Kernel.instance_method(:caller).arity == 0 rescue false)
  module Kernel
    # Cuadros: juego → caller (abajo) → anil_web_caller → caller original de Ruby.
    # Desde acá, el caller(1) que pidió el juego es el original con 2 cuadros más.
    def self.anil_web_caller(args)
      if args.empty?
        t = _mkxp_kernel_caller_alias(3)
        return t unless t.is_a?(Array) && !t.empty?
        t.pop # (como el motor: quita el "eval" del fondo)
        t[-1] = t[-1].sub(":in `<main>'", "") unless t.empty?
        return t
      end
      a = args[0]
      if a.is_a?(Range)
        b = (a.begin || 0) + 2
        e = a.end
        e += 2 if e && e >= 0
        _mkxp_kernel_caller_alias(a.exclude_end? ? (b...e) : (b..e))
      else
        _mkxp_kernel_caller_alias(a.to_i + 2, *args[1, 1])
      end
    end

    def self.caller(*args)
      Kernel.anil_web_caller(args)
    end

    def caller(*args)
      Kernel.anil_web_caller(args)
    end
    private :caller
  end
end

# ---------------------------------------------------------------------------------------------
# 6. Revisión de los scripts y plugins del juego (solo lee; no cambia nada)
# ---------------------------------------------------------------------------------------------
module AnilWeb
  NATIVE_MISSING = %w[socket openssl io/wait io/console io/nonblock fiddle win32ole pty readline
                      dbm gdbm syslog].freeze

  # Texto de los scripts → UTF-8 válido (para poder juntarlo en el log)
  def self.utf8(s)
    s = s.to_s.dup.force_encoding("UTF-8")
    s.valid_encoding? ? s : s.scrub("?")
  end

  # Cosas que en la web pueden comportarse distinto (se anotan en qué scripts aparecen)
  USE_PATTERNS = {
    "Win32API (cualquiera)" => /\bWin32API\.new\b/,
    "Thread.new" => /\bThread\.new\b/,
    "sleep" => /^[^#\n]*\bsleep[ (]\s*[\d.]/,
    "Fiddle/DL" => /\b(?:Fiddle|DL)::/,
    "System.launch / system()" => /\bSystem\.launch\b|^[^#\n]*\bsystem\(/,
    "Process.clock_gettime" => /\bProcess\.clock_gettime\b/,
  }.freeze

  # Lo que Ruby 3.2 quitó (la sección 11 lo vuelve a poner)
  OLD_RUBY_PATTERNS = {
    "File/Dir.exists?" => /\b(?:File|Dir|FileTest)\.exists\?/,
    "taint/trust" => /\.(?:un)?(?:taint|trust)\b|\.(?:tainted|untrusted)\?/,
    "Fixnum/Bignum" => /\b(?:Fixnum|Bignum)\b/,
    "Random::DEFAULT" => /\bRandom::DEFAULT\b/,
  }.freeze

  def self.kappa(s)
    s = s.to_s
    s.empty? ? s : s[0].upcase + s[1..-1]
  end

  def self.win32_imitated?(dll, func)
    return false unless defined?(Win32API_Impl)
    d = kappa(dll.to_s.chomp(".dll"))
    f = kappa(func)
    Win32API_Impl.const_defined?(d, false) && Win32API_Impl.const_get(d).const_defined?(f, false)
  rescue NameError
    false
  end

  def self.where(list)
    list = list.uniq
    list.size > 2 ? "#{list[0, 2].join(', ')} y #{list.size - 2} más" : list.join(", ")
  end

  # Texto de las secciones que tocan el dibujo de tiles (para la sección 13), por el nombre con que
  # se ejecutan
  @tilemap_code = {}

  def self.note_tilemap_section(label, code)
    @tilemap_code[label] = code
  end

  def self.scan_load(path)
    load_data(path)
  rescue StandardError => e
    log("no se pudo revisar #{path}: #{e.class}: #{e.message}")
    nil
  end

  def self.scan_game_scripts
    t = wall
    sections = []
    main = scan_load("Data/Scripts.rxdata")
    if main.is_a?(Array)
      # 3.º elemento: el nombre con que mkxp-z ejecuta la sección ("077:TilemapRenderer")
      main.each_with_index do |s, idx|
        next unless s.is_a?(Array) && s[2].is_a?(String)
        sections << [s[1].to_s, s[2], format("%03d:", idx).b + s[1].to_s.b]
      end
    end
    nmain = sections.size
    plugins = scan_load("Data/PluginScripts.rxdata")
    names = []
    if plugins.is_a?(Array)
      plugins.each do |pl|
        next unless pl.is_a?(Array) && pl[2].is_a?(Array)
        names << utf8(pl[0])
        pl[2].each do |scr|
          next unless scr.is_a?(Array) && scr[1].is_a?(String)
          label = "[#{pl[0]}] #{scr[0].to_s.tr('\\', '/').split('/')[-1]}"
          sections << [label, scr[1], label.b, true]
        end
      end
    end
    reqs = {}
    apis = {}
    uses = Hash.new { |h, k| h[k] = [] }
    old = Hash.new { |h, k| h[k] = [] }
    bytes = 0
    sections.each do |label, z, path, plugin|
      code = (Zlib::Inflate.inflate(z) rescue nil)
      next unless code
      code = code.b
      bytes += code.bytesize
      if code.include?("TilemapRenderer")
        # (el PluginManager de Essentials cambia las tabulaciones por dos espacios antes de ejecutar)
        note_tilemap_section(path, plugin ? code.gsub("\t", "  ") : code)
      end
      next # (Ombre su Insubria: il rapporto sui require e su Win32API serve solo a chi sviluppa; cosi' si parte prima)
      label = utf8(label)
      code.scan(/^[ \t]*require[ \t(]+["']([^"'\n]+)["']/) { |m| (reqs[utf8(m[0])] ||= []) << label }
      code.scan(/Win32API\.new\(\s*["']([^"'\n]+)["']\s*,\s*["']([^"'\n]+)["']/) { |m| (apis[[utf8(m[0]), utf8(m[1])]] ||= []) << label }
      USE_PATTERNS.each { |name, re| uses[name] << label if code =~ re }
      OLD_RUBY_PATTERNS.each { |name, re| old[name] << label if code =~ re }
    end
    log(format("scripts del juego: %d secciones + %d plugins (%d archivos), %.1f MB de código, revisados en %.1f s",
               nmain, names.size, sections.size - nmain, bytes / 1048576.0, wall - t))
    log("plugins: #{names.join(', ')}") unless names.empty?
    unless reqs.empty?
      list = reqs.map do |name, where_|
        n = name.sub(/\.(so|rb)\z/, "")
        tag = if STUBS.include?(n) then " (falsa)"
              elsif NATIVE_MISSING.include?(n) then " (FALTA en la web)"
              else ""
              end
        "#{name}#{tag} ← #{where(where_)}"
      end
      log("require en los scripts: #{list.join(' · ')}")
    end
    unless uses.empty?
      log("usos a revisar: " + uses.map { |name, w| "#{name} ← #{where(w)}" }.join(" · "))
    end
    unless old.empty?
      log("Ruby 3.1 en los scripts (en la web se imita): " + old.map { |name, w| "#{name} ← #{where(w)}" }.join(" · "))
    end
    missing = apis.reject { |(dll, func), _| win32_imitated?(dll, func) }
    log("Win32API usadas: #{apis.size}, sin imitar: #{missing.size}")
    unless missing.empty?
      log("Win32API sin imitar: " + missing.map { |(dll, func), w| "#{dll}/#{func} ← #{where(w)}" }.join(" · "))
    end
  rescue StandardError, ScriptError => e
    log("no se pudieron revisar los scripts: #{e.class}: #{e.message}")
  end
end

# ---------------------------------------------------------------------------------------------
# 17. La partida no puede quedar cortada
#    Essentials vacía el archivo de la partida y lo va escribiendo de a ~1 KB. Si la página se cierra justo ahí
#    (se recarga, o el teléfono la cierra por falta de memoria) el archivo queda cortado y el juego no abre más:
#    al leerlo da EOFError, y Añil espera un Marshal::RestoreError, que en Ruby no existe.
#    Arreglo: la partida se arma en memoria y se escribe de una vez, primero en una copia al lado
#    («….rxdata.copia») y después en su archivo: siempre hay una entera. Al leerla (punto 9), si la copia
#    empieza igual y es más larga, a la partida le falta el final y se usa la copia. No hace falta que la
#    lectura falle: una partida completa nunca es el comienzo de otra (Marshal sabe dónde termina).
#    (Está antes del punto 9, que la usa ya desde la revisión de scripts, mientras se carga este archivo.)
# ---------------------------------------------------------------------------------------------
module AnilWeb
  SAVE_COPY = ".copia"

  # La copia entera, si a lo que se leyó de la partida le falta el final; si no, nil.
  def self.save_whole(path, data)
    path = path.to_s
    return unless defined?(::SaveData::SAVE_DIR) && path.start_with?(::SaveData::SAVE_DIR) && path.end_with?(".rxdata")
    copy = path + SAVE_COPY
    return unless ::File.file?(copy) && ::File.size(copy) > data.bytesize
    whole = ::File.binread(copy)
    whole if whole.byteslice(0, data.bytesize) == data.b
  rescue StandardError
    nil
  end

  def self.save_write(path, data)
    ::File.open(path, "wb") do |f|
      f.write(data)
      f.fsync
    end
  end

  def self.save_mend(path, data)
    save_write(path, data)
    log("#{::File.basename(path)} había quedado cortada (la página se cerró mientras se guardaba): se recuperó de la copia")
  rescue StandardError => e
    log("no se pudo arreglar #{::File.basename(path)}: #{e.class}: #{e.message}")
  end

  def self.whole_saves
    return if @adjusted[:whole_saves] || !defined?(::SaveData) || !::SaveData.respond_to?(:compile_save_hash)
    @adjusted[:whole_saves] = true
    ok = wrap(::SaveData.singleton_class, :save_to_file, "whole") do |_orig, args, _blk|
      data = ::Marshal.dump(compile_save_hash)
      [args[0] + AnilWeb::SAVE_COPY, args[0]].each { |path| AnilWeb.save_write(path, data) }
    end
    log("la partida se guarda de una vez y con copia") if ok
  end
end

Marshal.const_set(:RestoreError, EOFError) unless Marshal.const_defined?(:RestoreError, false)

# ---------------------------------------------------------------------------------------------
# 9. Marshal.load de un archivo: leerlo entero de una vez
#    En el motor web cada lectura de un archivo del juego vuelve a posicionarse (eso descarta el
#    búfer) y termina en una operación del disco del sitio (OPFS), que en el iPhone es lenta.
#    Marshal.load (y load_data, que lo usa) lee de a ~1 KB: un archivo de datos de varios MB son
#    decenas de miles de operaciones (en Añil, PkmnAnimations.rxdata tardaba 41 s).
#    Arreglo: si le pasan un archivo abierto, se lee de una vez lo que falta, se carga desde
#    memoria (StringIO) y el archivo queda en la misma posición que habría dejado Marshal (sirve
#    para los juegos que guardan varios objetos seguidos en un archivo).
#    (Está antes de la revisión de scripts para que también la acelere.)
# ---------------------------------------------------------------------------------------------
module AnilWeb
  def self.stringio?
    return @stringio unless @stringio.nil?
    @stringio = begin
      require "stringio" unless defined?(StringIO)
      true
    rescue LoadError, StandardError => e
      log("sin StringIO (#{e.class}): Marshal.load lee como siempre")
      false
    end
  end
end

class << Marshal
  alias_method(:anil_web_load, :load) unless method_defined?(:anil_web_load)

  def load(src, *rest, **kw)
    return anil_web_load(src, *rest, **kw) unless src.is_a?(File) && AnilWeb.stringio?
    begin
      pos = src.pos
      data = src.read
    rescue StandardError
      return anil_web_load(src, *rest, **kw)
    end
    whole = AnilWeb.save_whole(src.path, data) if pos == 0 # (una partida cortada: ver el punto 17)
    result = nil
    # StringIO.open con bloque, no StringIO.new: si Marshal.load falla, el error tiene que salir pasando por un cierre
    # hecho en C (como este). Si se lo atrapa directo, el motor queda con la pila desalineada y se cae en la siguiente
    # función propia («b.stack_ptr % WASMSTACKALIGN == 0»). Probado: de 25 errores distintos, solo pasa con este.
    StringIO.open(whole || data) do |io|
      result = anil_web_load(io, *rest, **kw)
      (src.pos = pos + io.pos) rescue nil
    end
    AnilWeb.save_mend(src.path, whole) if whole
    result
  end

  alias_method(:restore, :load)
end

AnilWeb.scan_game_scripts

# ---------------------------------------------------------------------------------------------
# 7. Seguimiento de la carga (para encontrar dónde se traba un juego sin poder depurarlo)
#    Mientras el juego carga (antes del primer cuadro):
#    - cada script y archivo de plugin que empieza a correr se avisa a la página con una línea
#      "[anil-web] »s …" (la página no la guarda en el log; muestra la última y la anota si se traba);
#    - cada load_data / File.open / Dir.glob se avisa con "[anil-web] »f …";
#    - los scripts que tardan más de 2 s y las primeras excepciones se anotan en el log;
#    - cada 5 s (si el juego sigue haciendo algo) se anota un resumen de actividad.
#    Después del primer cuadro solo quedan los contadores y las excepciones (sin líneas por script).
# ---------------------------------------------------------------------------------------------
module AnilWeb
  MAX_RAISE_LOG = 25
  @loading = true
  @pr = { script: "(precarga)", t_script: wall, scripts: 0, load_data: 0, last_data: nil, bitmaps: 0,
          last_bitmap: nil, files: 0, last_file: nil, raises: 0, last_raise: nil }
  @beat_t = wall
  @in_hook = false

  class << self
    attr_reader :loading
  end

  def self.quiet(kind, text)
    $stdout.puts("[anil-web] »#{kind} #{text}")
  rescue StandardError
    nil
  end

  def self.short(x, n = 90)
    t = utf8(x)
    t.size > n ? t[0, n] + "…" : t
  end

  def self.beat
    t = wall
    return if t - @beat_t < 5
    @beat_t = t
    pr = @pr
    parts = ["script «#{pr[:script]}» (#{pr[:scripts]} hasta ahora)"]
    parts << "load_data #{pr[:load_data]} (último #{pr[:last_data]})" if pr[:load_data] > 0
    parts << "imágenes #{pr[:bitmaps]} (última #{short(pr[:last_bitmap])})" if pr[:bitmaps] > 0
    parts << "archivos #{pr[:files]} (último #{short(pr[:last_file])})" if pr[:files] > 0
    parts << "excepciones #{pr[:raises]} (última #{pr[:last_raise]})" if pr[:raises] > 0
    log(format("actividad a los %.0f s: ", t - START_WALL) + parts.join(" · "))
  end

  # Lo que pasó desde el último Graphics.update (para explicar los tirones: sección 14)
  # clave => [veces, segundos, último detalle]
  @lf = {}
  def self.lf_add(key, dt, detail = nil)
    e = (@lf[key] ||= [0, 0.0, nil])
    e[0] += 1
    e[1] += dt
    e[2] = detail if detail
  end

  # Llamado desde los ganchos: cuenta y, si cargando, avisa a la página.
  def self.track(kind, what)
    return if @in_hook
    @in_hook = true
    begin
      case kind
      when :data
        @pr[:load_data] += 1
        @pr[:last_data] = short(what)
        quiet("f", "load_data #{@pr[:last_data]}") if @loading
      when :bitmap
        @pr[:bitmaps] += 1
        @pr[:last_bitmap] = what
        return unless (@pr[:bitmaps] & 15).zero? # (frecuente: el reloj se mira cada 16)
      when :file
        @pr[:files] += 1
        @pr[:last_file] = what
        return unless (@pr[:files] & 63).zero? # (muy frecuente: el reloj se mira cada 64)
      when :open
        @pr[:files] += 1
        @pr[:last_file] = short(what)
        quiet("f", "open #{@pr[:last_file]}") if @loading
      end
      beat
    ensure
      @in_hook = false
    end
  end

  def self.on_compiled(path)
    t = wall
    if t - @pr[:t_script] > 2
      log(format("«%s» tardó %.1f s", @pr[:script], t - @pr[:t_script]))
    end
    @pr[:script] = short(path, 120)
    @pr[:t_script] = t
    @pr[:scripts] += 1
    quiet("s", @pr[:script]) if @loading
    beat
  end

  def self.on_raise(e, path, line)
    return if @in_hook
    if @pr[:raises] >= MAX_RAISE_LOG
      # ya no se anotan: solo se cuentan (rápido; hay juegos que lanzan excepciones en cada cuadro)
      @pr[:raises] += 1
      @pr[:last_raise] = e.class
      return
    end
    @in_hook = true
    begin
      @pr[:raises] += 1
      msg = e.is_a?(NameError) ? e.name.to_s : e.message.to_s
      desc = "#{e.class}: #{short(msg, 100)} (#{short(path, 60)}:#{line})"
      @pr[:last_raise] = desc
      log("excepción ##{@pr[:raises]}: #{desc}")
      log("(no se anotan más excepciones; se siguen contando)") if @pr[:raises] == MAX_RAISE_LOG
      beat
    rescue StandardError
      nil
    ensure
      @in_hook = false
    end
  end

  # Dónde se llamó al método enganchado (archivo:línea del juego). Nunca lanza excepciones:
  # un gancho de diagnóstico no puede romper el juego.
  # skip: nombres de métodos que no cuentan (p. ej. los que envuelven a System.uptime, como el turbo)
  def self.called_from(depth = 2, skip = nil)
    locs = caller_locations(depth, skip ? 8 : 1) || []
    loc = skip ? locs.find { |l| !skip.include?(l.base_label.to_s) } : locs.first
    loc ? "#{loc.path}:#{loc.lineno}" : "?"
  rescue StandardError
    "?"
  end

  # depth (para caller_locations desde called_from): 3 = el código del juego que llamó al gancho
  def self.note_call(what, depth = 3, skip = nil)
    return if @in_hook
    @in_hook = true
    begin
      where = called_from(depth, skip)
      log_once("call:#{what}:#{where}", "#{what} desde #{short(where)}")
    rescue StandardError
      nil
    ensure
      @in_hook = false
    end
  end

  def self.first_frame
    t = wall
    @loading = false
    @tp_compiled.disable if @tp_compiled
    log(format("primer cuadro (%.1f s desde la precarga; %d scripts, %d load_data, %d imágenes, %d excepciones)",
               t - START_WALL, @pr[:scripts], @pr[:load_data], @pr[:bitmaps], @pr[:raises]))
  end

  def self.start_tracking
    @tp_compiled = TracePoint.new(:script_compiled) do |tp|
      path = (tp.instruction_sequence.path rescue nil).to_s
      on_compiled(path) if path =~ /\A\d{3}:|\A\[/
    end
    @tp_compiled.enable
    @tp_raise = TracePoint.new(:raise) do |tp|
      on_raise(tp.raised_exception, tp.path, tp.lineno)
    end
    @tp_raise.enable
  rescue StandardError => e
    log("no se pudo activar el seguimiento: #{e.class}: #{e.message}")
  end
end

module Kernel
  if method_defined?(:load_data) || private_method_defined?(:load_data)
    alias_method(:anil_web_load_data, :load_data) unless private_method_defined?(:anil_web_load_data)
    def load_data(*args)
      AnilWeb.track(:data, args[0])
      t = AnilWeb.wall
      r = anil_web_load_data(*args)
      dt = AnilWeb.wall - t
      AnilWeb.lf_add(:datos, dt, args[0])
      AnilWeb.log(format("load_data %s tardó %.1f s", AnilWeb.short(args[0]), dt)) if dt > 1
      r
    end
    private :load_data
  end
end

class << File
  alias_method(:anil_web_open, :open) unless method_defined?(:anil_web_open)
  def open(*args, **kw, &block)
    AnilWeb.track(:open, args[0]) if args[0].is_a?(String)
    anil_web_open(*args, **kw, &block)
  end
  alias_method(:anil_web_exist, :exist?) unless method_defined?(:anil_web_exist)
  def exist?(f)
    AnilWeb.track(:file, f)
    anil_web_exist(f)
  end
end

class << FileTest
  alias_method(:anil_web_exist, :exist?) unless method_defined?(:anil_web_exist)
  def exist?(f)
    AnilWeb.track(:file, f)
    anil_web_exist(f)
  end
end

class << Dir
  alias_method(:anil_web_glob, :glob) unless method_defined?(:anil_web_glob)
  def glob(*args, **kw, &block)
    AnilWeb.track(:open, "Dir.glob #{args[0].inspect}")
    anil_web_glob(*args, **kw, &block)
  end
  alias_method(:anil_web_aref, :[]) unless method_defined?(:anil_web_aref)
  def [](*args, **kw)
    AnilWeb.track(:open, "Dir[] #{args[0].inspect}")
    anil_web_aref(*args, **kw)
  end
end

# (el caché de imágenes del laboratorio está en la sección 16; hasta que carga, sin caché)
module AnilWeb
  @img_on = false
  class << self
    attr_accessor :img_on
  end

  def self.img_done(_how, dt, path)
    lf_add(:imagenes, dt, path)
  end

  # Bitmaps creados en el cuadro (leídos o en blanco) y sus píxeles: el motor los sube a la GPU
  @bmp_n = 0
  @bmp_px = 0
  def self.bmp_new(w, h)
    return unless w.is_a?(Integer) && h.is_a?(Integer)
    @bmp_n += 1
    @bmp_px += w * h
  end

  def self.bmp_take
    r = [@bmp_n, @bmp_px]
    @bmp_n = 0
    @bmp_px = 0
    r
  end
end

if defined?(Bitmap)
  class Bitmap
    alias_method(:anil_web_initialize, :initialize) unless private_method_defined?(:anil_web_initialize)
    def initialize(*args)
      unless args[0].is_a?(String)
        r = anil_web_initialize(*args)
        AnilWeb.bmp_new(args[0], args[1]) if args.size == 2
        return r
      end
      AnilWeb.track(:bitmap, args[0])
      t = AnilWeb.wall
      how = nil
      begin
        # LABORATORIO (sección 16, interruptor img): la segunda vez, copia de la imagen ya leída
        how = AnilWeb.img_init(self, args[0]) if args.size == 1 && AnilWeb.img_on
        anil_web_initialize(*args) unless how
        AnilWeb.bmp_new(width, height)
      ensure
        AnilWeb.img_done(how, AnilWeb.wall - t, args[0])
      end
    end
  end
end

if defined?(Win32API) && Win32API.method_defined?(:call)
  class Win32API
    alias_method(:anil_web_call, :call) unless method_defined?(:anil_web_call)
    def call(*args)
      AnilWeb.log_once("w32:#{@dll}/#{@func}", "Win32API usada por el juego: #{@dll}/#{@func}")
      anil_web_call(*args)
    end
  end
end

# (OJO: mkxp-z reemplaza Kernel#caller por una versión SIN argumentos; caller(1, 1) da
#  ArgumentError. Por eso se usa AnilWeb.called_from, que usa caller_locations y nunca falla.)
module Kernel
  alias_method(:anil_web_sleep, :sleep) unless private_method_defined?(:anil_web_sleep)
  def sleep(*args)
    AnilWeb.note_call("sleep(#{args.join(', ')})")
    anil_web_sleep(*args)
  end
  private :sleep
end

class << Thread
  alias_method(:anil_web_new, :new) unless method_defined?(:anil_web_new)
  def new(*args, &block)
    AnilWeb.note_call("Thread.new")
    anil_web_new(*args, &block)
  end
end

AnilWeb.start_tracking

# ---------------------------------------------------------------------------------------------
# 8. System.uptime que no se congela dentro de un cuadro largo
#    En el motor web, System.uptime (y el reloj monotónico) es el tiempo de los cuadros de
#    RetroArch: solo avanza cuando el juego llama a Graphics.update. Essentials tiene esperas
#    activas sin Graphics.update, p. ej. al mostrar un error (pbPrintException y el error de
#    plugins esperan 0,5 s con `until System.uptime - t >= 0.5; Input.update; …`): en la web esa
#    espera no termina nunca y el juego queda colgado sin avisar.
#    Arreglo: mientras el reloj del motor no cambia, si dentro del mismo cuadro ya pasaron más de
#    0,1 s reales, System.uptime suma el tiempo real que pasó. En los cuadros normales (que duran
#    mucho menos) devuelve exactamente lo mismo que el motor. Nunca va hacia atrás.
# ---------------------------------------------------------------------------------------------
module AnilWeb
  UPTIME_GRACE = 0.1 # s reales dentro de un mismo cuadro antes de empezar a avanzar
  UPTIME_WRAPPERS = %w[uptime real_uptime unscaled_uptime].freeze # (el turbo de Añil envuelve System.uptime)
  @up_o = nil      # último valor del reloj del motor
  @up_w0 = 0.0     # hora real en que se vio ese valor por primera vez
  @up_off = 0.0    # ajuste acumulado (para no ir nunca hacia atrás)
  @up_last = 0.0   # último valor devuelto
  @up_noted = false
  @up_n = 0
  @up_extra = 0.0

  def self.uptime(o)
    @up_calls += 1
    if o != @up_o
      @up_o = o
      @up_n = 0
      @up_w0 = wall # (una vez por cuadro)
      @up_extra = 0.0
      @up_noted = false
      v = o + @up_off
      if v < @up_last
        @up_off += @up_last - v
        v = @up_last
      end
    else
      # Essentials lo llama cientos de veces por cuadro: el reloj real se mira cada 64 llamadas
      @up_n += 1
      if (@up_n & 63).zero?
        extra = wall - @up_w0 - UPTIME_GRACE
        if extra > @up_extra
          @up_extra = extra
          unless @up_noted || @in_hook
            @up_noted = true
            note_call("cuadro largo: el reloj del motor no avanzó en más de #{UPTIME_GRACE} s; System.uptime usa el real", 4, UPTIME_WRAPPERS)
          end
        end
      end
      v = o + @up_off + @up_extra
      v = @up_last if v < @up_last
    end
    @up_last = v
  rescue StandardError
    o
  end

  # ¿Este cuadro ya duró tanto que System.uptime avanza adentro? (después de haberlo llamado en este cuadro)
  def self.long_frame? = wall - @up_w0 > UPTIME_GRACE
end

if defined?(System) && System.respond_to?(:uptime)
  module System
    class << self
      alias_method(:anil_web_uptime, :uptime) unless method_defined?(:anil_web_uptime)
      def uptime
        AnilWeb.uptime(anil_web_uptime)
      end
    end
  end
end

# ---------------------------------------------------------------------------------------------
# 10. Ajustes para la versión web
#    a) Cuadros por segundo como en escritorio. En escritorio, con "syncToRefreshrate": true en
#       mkxp.json (lo trae Essentials v21 y Añil), el juego corre a la frecuencia de la pantalla
#       (60) y con "fixedFramerate" a ese número. El motor web ignora esas dos opciones y usa el
#       valor de RGSS1 (40 cuadros por segundo). Acá se lee mkxp.json y se fija ese valor; si un
#       script cambia Graphics.frame_rate se ignora (en escritorio tampoco cambia la velocidad).
#    b) Graphics.scale= y Graphics.resize_window sin efecto: en la web cambian el tamaño de la imagen
#       que sale del motor y la imagen se achica o se corta. La página ya ajusta la imagen a la pantalla.
#    c) Essentials (cuando ya cargaron los scripts del juego):
#       - las opciones «Tamaño Pantalla», «VSync» y «Entrada de Texto» se quitan del menú: en la web no
#         funcionan (VSync reescribe mkxp.json y pide reiniciar el juego);
#       - escribir texto usa siempre la grilla de letras (flechas + A): el teclado del iPhone todavía no
#         llega al juego, y con «Teclado» no se podía poner nombre al personaje ni buscar en la PC.
# ---------------------------------------------------------------------------------------------
module AnilWeb
  WEB_HIDDEN_OPTIONS = %i[screen_size vsync text_input_style].freeze

  # mkxp.json del juego (JSON5, con comentarios). Si no se entiende, se buscan las dos claves a mano.
  def self.game_config
    text = (File.open("mkxp.json", "rb") { |f| f.read } rescue nil)
    return nil unless text
    text = text.force_encoding("UTF-8")
    cfg = (HTTPLite::JSON.parse(text) rescue nil)
    return cfg if cfg.is_a?(Hash)
    plain = text.gsub(%r{^\s*//[^\n]*}, "")
    cfg = {}
    cfg["syncToRefreshrate"] = ($1 == "true") if plain =~ /"syncToRefreshrate"\s*:\s*(true|false)/
    cfg["fixedFramerate"] = $1.to_i if plain =~ /"fixedFramerate"\s*:\s*(-?\d+)/
    cfg
  rescue StandardError
    nil
  end

  def self.desktop_frame_rate
    cfg = game_config
    return nil unless cfg.is_a?(Hash)
    return [60, "syncToRefreshrate"] if cfg["syncToRefreshrate"] == true
    return [cfg["fixedFramerate"].to_i, "fixedFramerate"] if cfg["fixedFramerate"].to_i > 0
    nil
  end

  FRAME_RATE, FRAME_RATE_WHY = (desktop_frame_rate rescue nil)
  ENGINE_FRAME_RATE = (Graphics.frame_rate rescue 40)

  # Ajustes propios de la web, en la carpeta de partidas (anil-web-ajustes.txt, líneas "clave=valor").
  # Multi Save y Essentials solo miran los .rxdata, así que no lo confunden con una partida.
  SETTINGS_FILE = "anil-web-ajustes.txt"

  def self.settings_path
    dir = (System.data_directory rescue nil)
    return nil unless dir.is_a?(String) && !dir.empty?
    File.join(dir, SETTINGS_FILE)
  end

  def self.read_settings
    path = settings_path
    text = path && File.file?(path) ? (File.open(path, "rb") { |f| f.read } rescue nil) : nil
    h = {}
    text.to_s.each_line { |l| h[$1] = $2.strip if l.chomp =~ /\A\s*([a-z_]+)\s*=\s*(.*)\z/ }
    h
  end

  def self.write_settings(h)
    path = settings_path or return
    File.open(path, "wb") { |f| h.each { |k, v| f.write("#{k}=#{v}\n") } }
  rescue StandardError => e
    log("no se pudo guardar #{SETTINGS_FILE}: #{e.class}: #{e.message}")
  end

  # Límite de cuadros por segundo elegido en Opciones (sección 12): un número, 0 (los que dé la pantalla) o nil (los del juego)
  FPS_LIMITS = [30, 40, 60, 90, 120, 0].freeze
  @fps_limit = begin
    s = read_settings
    limit = s["fps"] ? s["fps"].to_i : s["ahorro"] == "1" ? 30 : nil # («ahorro»: así se llamaba, y era solo 30)
    limit if FPS_LIMITS.include?(limit)
  rescue StandardError
    nil
  end
  @screen_hz = 60 # refrescos por segundo de la pantalla (los dice la página)
  @fps_names = [] # lo que se ve en Opciones

  class << self
    attr_reader :fps_limit, :screen_hz, :fps_names
  end

  # Cuadros por segundo que se mantienen (nil: los que ponga el juego). Más que los que da la pantalla no se pueden ver.
  # (Si la pantalla va a menos de 60, como el iPhone en bajo consumo, no se toca nada: el juego sigue en 60 y muestra los que puede)
  def self.target_fps
    return FRAME_RATE unless @fps_limit
    most = [@screen_hz, 60].max
    @fps_limit == 0 ? most : [@fps_limit, most].min
  end

  # Los límites que tienen sentido en esta pantalla. El último es «Máx»
  def self.fps_limits
    FPS_LIMITS.select { |n| n <= 60 || n < @screen_hz }.sort_by { |n| n == 0 ? 1000 : n }
  end

  def self.apply_frame_rate
    @fps_names.replace(fps_limits.map { |n| n == 0 ? "Máx" : n.to_s })
    fps = target_fps
    return unless fps && Graphics.respond_to?(:anil_web_set_frame_rate)
    before = (Graphics.frame_rate rescue 0)
    return if @fps_set == fps && before == fps
    @fps_set = fps
    Graphics.anil_web_set_frame_rate(fps)
    why = @fps_limit ? "elegido en Opciones: #{@fps_limit == 0 ? "todos los de la pantalla" : @fps_limit}" :
                       "como en escritorio: \"#{FRAME_RATE_WHY}\" en mkxp.json; el motor web usaba #{before}"
    log("cuadros por segundo: #{fps} (#{why})")
    perf_reset(wall, (Graphics.frame_count rescue 0)) if @pf
  rescue StandardError => e
    log("no se pudo fijar los cuadros por segundo: #{e.class}: #{e.message}")
  end

  def self.fps_limit=(limit)
    return if limit == (@fps_limit || 60)
    @fps_limit = limit
    s = read_settings
    s.delete("ahorro")
    s["fps"] = limit
    write_settings(s)
    apply_frame_rate
  end

  def self.screen_hz=(hz)
    return if hz == @screen_hz || !hz.between?(20, 1000)
    @screen_hz = hz
    apply_frame_rate
  end

  # --- c) Ajustes a Essentials, una vez cargados los scripts del juego ---
  ADJUST_AT = [1, 30, 120, 600].freeze # cuadros en que se revisa (algunos plugins se cargan tarde)
  @adj_n = 0
  @adj_i = 0
  @adjusted = {}

  def self.adjust_game_tick
    return if @adj_i >= ADJUST_AT.size
    @adj_n += 1
    return if @adj_n < ADJUST_AT[@adj_i]
    @adj_i += 1
    adjust_game
  end

  # (fast_tiles antes de map_profile: compara el texto de TilemapRenderer#update antes de envolverlo)
  ADJUSTMENTS = %i[hide_web_options grid_text_entry no_vsync_rewrite map_buttons fps_option fast_tiles map_profile
                   long_frames follower_steps lab_gc lab_pre lab_tiles lab_tilex lab_dark lab_ev lab_spawn lab_rand lab_dex
                   lab_species lab_paths lab_bag whole_saves].freeze

  def self.adjust_game
    ADJUSTMENTS.each do |m|
      begin
        send(m) if respond_to?(m)
      rescue StandardError => e
        log_once("adjust:#{m}:#{e.class}", "ajustes para la web (#{m}): #{e.class}: #{e.message}")
      end
    end
  end

  def self.hide_web_options
    return unless defined?(MenuHandlers) && MenuHandlers.respond_to?(:each)
    found = []
    MenuHandlers.each(:options_menu) { |opt, _h| found << opt if WEB_HIDDEN_OPTIONS.include?(opt) }
    return if found.empty?
    found.each do |opt|
      if MenuHandlers.respond_to?(:remove)
        MenuHandlers.remove(:options_menu, opt)
      else
        MenuHandlers.each(:options_menu) { |o, h| h["condition"] = proc { false } if o == opt && h.is_a?(Hash) }
      end
    end
    log("opciones quitadas del menú (no funcionan en la web): #{found.join(', ')}")
  end

  # Texto del cuadro de mensaje (sin códigos de formato) para usarlo de título en la grilla
  def self.plain_message(msgwindow)
    t = (msgwindow.text.to_s rescue "")
    t = t.gsub(/\\[A-Za-z]+\[[^\]]*\]|\\[A-Za-z]|<[^>]*>/, "").gsub(/\s+/, " ").strip
    t.size > 60 ? t[0, 60] : t
  rescue StandardError
    ""
  end

  # Pide un texto con la grilla de letras de Essentials (en lugar del teclado)
  def self.grid_text(msgwindow, currenttext, maxlength)
    ret = pbEnterText(plain_message(msgwindow), 0, maxlength.to_i > 0 ? maxlength.to_i : 32, currenttext.to_s)
    ret.nil? ? currenttext.to_s : ret
  end

  def self.grid_text_entry
    if !@adjusted[:entry] && defined?(PokemonEntryScene) && defined?(PokemonEntryScene2) &&
       !(PokemonEntryScene2 <= PokemonEntryScene)
      @adjusted[:entry] = true
      class << PokemonEntryScene
        alias_method(:anil_web_new, :new) unless method_defined?(:anil_web_new)
        def new(*args, &blk)
          AnilWeb.log_once(:entry_grid, "escribir texto: se abrió la grilla de letras")
          PokemonEntryScene2.new(*args, &blk)
        end
      end
      log("escribir texto: siempre con la grilla de letras (el teclado del iPhone todavía no llega al juego)")
    end
    # Cuadros de texto libre dentro de un mensaje (búsquedas en la PC, la Bolsa y la Pokédex, regalo misterioso)
    if !@adjusted[:free] && Object.private_method_defined?(:pbFreeText) && Object.private_method_defined?(:pbEnterText)
      @adjusted[:free] = true
      Object.class_eval do
        alias_method(:anil_web_pbFreeText, :pbFreeText)
        def pbFreeText(msgwindow, currenttext, _passwordbox, maxlength, _width = 240)
          AnilWeb.grid_text(msgwindow, currenttext, maxlength)
        end
        private :pbFreeText
        if private_method_defined?(:pb_free_text_with_on_input)
          alias_method(:anil_web_pb_free_text_with_on_input, :pb_free_text_with_on_input)
          def pb_free_text_with_on_input(msg_window, current_text, _password_box, max_length, _width = 240, _on_input = nil)
            AnilWeb.grid_text(msg_window, current_text, max_length)
          end
          private :pb_free_text_with_on_input
        end
      end
    end
  end

  # La opción VSync reescribe mkxp.json y cierra el juego para reiniciarlo: en la web no sirve
  def self.no_vsync_rewrite
    return if @adjusted[:vsync]
    return unless defined?(PokemonSystem) && PokemonSystem.method_defined?(:update_vsync)
    @adjusted[:vsync] = true
    PokemonSystem.class_eval do
      alias_method(:anil_web_update_vsync, :update_vsync)
      def update_vsync(*_args)
        AnilWeb.log_once(:vsync, "VSync: no se cambia en la web (no reescribe mkxp.json ni reinicia el juego)")
        nil
      end
    end
  end
end

module Graphics
  class << self
    if method_defined?(:frame_rate=)
      alias_method(:anil_web_set_frame_rate, :frame_rate=) unless method_defined?(:anil_web_set_frame_rate)

      def frame_rate=(value)
        if (fps = AnilWeb.target_fps)
          if value.to_i != fps
            why = AnilWeb.fps_limit ? "elegido en Opciones" : "como en escritorio con \"#{AnilWeb::FRAME_RATE_WHY}\""
            AnilWeb.log_once("fr:#{value}", "Graphics.frame_rate = #{value}: se mantiene #{fps} (#{why})")
          end
          return value
        end
        anil_web_set_frame_rate(value)
      end
    end

    %i[scale= resize_window].each do |m|
      next unless method_defined?(m)
      alias_method(:"anil_web_#{m.to_s.delete('=')}", m) unless method_defined?(:"anil_web_#{m.to_s.delete('=')}")
      define_method(m) do |*args|
        AnilWeb.log_once("size:#{m}", "Graphics.#{m}(#{args.map(&:inspect).join(', ')}): sin efecto en la web (la página ajusta la imagen a la pantalla)")
        m == :scale= ? args[0] : nil
      end
    end
  end
end

AnilWeb.apply_frame_rate

# ---------------------------------------------------------------------------------------------
# 11. Funciones que Ruby 3.2 quitó (escritorio: Ruby 3.1; web: Ruby 3.3)
#    En Ruby 3.1 existían (con aviso de "obsoleto") y los juegos de Essentials las siguen usando:
#    p. ej. Añil, en la escena de combate (File.exists? al buscar el fondo) → el juego se cerraba en el
#    primer combate. Acá vuelven con el mismo comportamiento que en 3.1. La primera vez que se usa cada
#    una desde un lugar se anota en el log (hasta 20 avisos).
#    Ojo: el motor ya trae File.exists?, Dir.exists?, FileTest.exists? y Kernel#=~, pero ocultas salvo
#    que mkxp.json pida "syntaxTransform" (imitar un Ruby viejo, cosa que Añil no pide): method_defined?
#    dice que existen y al llamarlas da NoMethodError. Por eso se prueba llamándolas, no preguntando.
# ---------------------------------------------------------------------------------------------
module AnilWeb
  @old_ruby_notes = 0

  def self.old_ruby(what)
    return if @old_ruby_notes >= 20 || @in_hook
    @old_ruby_notes += 1
    note_call("#{what} (Ruby 3.1; en la web se imita)", 4)
  end

  # true si llamarla da NoMethodError (no existe, o el motor la tiene oculta).
  # La prueba no se anota como excepción en el log (en la v8 aparecían como "excepción #1…#10").
  def self.missing?
    prev = @in_hook
    @in_hook = true
    begin
      yield
      false
    rescue NoMethodError
      true
    rescue StandardError
      false
    ensure
      @in_hook = prev
    end
  end
end

if AnilWeb.missing? { File.exists?(".") }
  class << File
    def exists?(path)
      AnilWeb.old_ruby("File.exists?")
      exist?(path)
    end
  end
end

if AnilWeb.missing? { Dir.exists?(".") }
  class << Dir
    def exists?(path)
      AnilWeb.old_ruby("Dir.exists?")
      exist?(path)
    end
  end
end

if AnilWeb.missing? { FileTest.exists?(".") }
  module FileTest
    def self.exists?(path)
      AnilWeb.old_ruby("FileTest.exists?")
      exist?(path)
    end
  end
end

module Kernel
  # (taint/trust no hacían nada desde Ruby 2.7)
  %i[taint untaint trust untrust].each do |m|
    define_method(m) { self } if AnilWeb.missing? { Object.new.__send__(m) }
  end
  %i[tainted? untrusted?].each do |m|
    define_method(m) { false } if AnilWeb.missing? { Object.new.__send__(m) }
  end
end

# En 3.1, `objeto =~ algo` daba nil para cualquier objeto que no lo definiera (p. ej. un número)
if AnilWeb.missing? { Object.new =~ /x/ }
  class Object
    def =~(_other)
      nil
    end
  end
end

Object.const_set(:Fixnum, Integer) unless Object.const_defined?(:Fixnum)
Object.const_set(:Bignum, Integer) unless Object.const_defined?(:Bignum)
Random.const_set(:DEFAULT, Random) unless Random.const_defined?(:DEFAULT, false)

# ---------------------------------------------------------------------------------------------
# 12. Botones de la página en el mapa, cuadros por segundo y perfil del mapa
#    a) Como en los Pokémon de Game Boy: la página manda «Menú» como BACK + Input::SHIFT (una marca
#       que los juegos de Essentials no usan) y «B» como BACK solo. En el mapa (Scene_Map#call_menu)
#       el menú se abre solo con «Menú»; B no lo abre y, mantenido, corre (Game_Player#can_run? lo
#       toma como ACTION, igual que «Correr»). En menús y combates B y «Menú» siguen siendo BACK.
#    b) Opción «FPS (web)» en Opciones: 30, 40, 60 y más, hasta los que dé la pantalla. Con menos, el equipo calienta menos.
#       Essentials v21 mide el tiempo con el reloj (en escritorio corre a lo que dé el monitor): la velocidad del juego no cambia.
#    c) Perfil del mapa: cada 10 s, si se estuvo en el mapa, el log dice cuánto tarda cada parte del
#       cuadro (eventos, sprites, jugador…), para saber qué conviene optimizar.
# ---------------------------------------------------------------------------------------------
module AnilWeb
  MENU_MARK = (Input::SHIFT rescue nil)
  RUN_KEY = (Input::A rescue nil) # ACTION en Essentials v21 (mantener = correr)
  $anil_web_fake_run = false

  # Envuelve un método ya definido, una sola vez: alias + método nuevo que llama al original.
  # (No se usa prepend: si un script hiciera alias del método después, quedaría en un bucle infinito.)
  def self.wrap(klass, meth, tag, &body)
    priv = klass.private_method_defined?(meth)
    return false unless priv || klass.method_defined?(meth)
    orig = :"anil_web_#{tag}_#{meth.to_s.delete('?')}"
    return false if klass.method_defined?(orig) || klass.private_method_defined?(orig)
    klass.send(:alias_method, orig, meth)
    klass.send(:define_method, meth) { |*args, &blk| instance_exec(orig, args, blk, &body) }
    # (con argumentos con nombre: llegan al original como argumentos con nombre, igual que sin el gancho)
    klass.send(:ruby2_keywords, meth) if klass.respond_to?(:ruby2_keywords, true)
    klass.send(:private, meth) if priv
    true
  end

  def self.menu_mark?
    Input.press?(MENU_MARK)
  end

  def self.b_alone_trigger?
    Input.trigger?(Input::B) && !menu_mark?
  end

  def self.b_alone_press?
    Input.press?(Input::B) && !menu_mark?
  end

  def self.map_buttons
    return unless MENU_MARK && RUN_KEY
    if !@adjusted[:menu_b] && defined?(Scene_Map)
      @adjusted[:menu_b] = true
      ok = wrap(Scene_Map, :call_menu, "menu") do |orig, args, blk|
        if AnilWeb.b_alone_trigger?
          $game_temp.menu_calling = false if $game_temp.respond_to?(:menu_calling=)
          $game_temp.menu_beep = false if $game_temp.respond_to?(:menu_beep=)
          AnilWeb.log_once(:b_map, "B en el mapa: no abre el menú (lo abre «Menú»)")
          next nil
        end
        __send__(orig, *args, &blk)
      end
      log("botones: en el mapa B no abre el menú (lo abre «Menú») y mantenido corre, como en Game Boy") if ok
    end
    if !@adjusted[:run_b] && defined?(Game_Player)
      @adjusted[:run_b] = true
      # Mientras can_run? pregunta con B mantenido (sin «Menú»), ACTION cuenta como apretado
      wrap(Input.singleton_class, :press?, "run") do |orig, args, blk|
        next true if $anil_web_fake_run && args[0] == AnilWeb::RUN_KEY
        __send__(orig, *args, &blk)
      end
      wrap(Game_Player, :can_run?, "run") do |orig, args, blk|
        next __send__(orig, *args, &blk) if $anil_web_fake_run || !AnilWeb.b_alone_press? || Input.press?(AnilWeb::RUN_KEY)
        $anil_web_fake_run = true
        begin
          r = __send__(orig, *args, &blk)
        ensure
          $anil_web_fake_run = false
        end
        AnilWeb.log_once(:b_run, "B mantenido en el mapa: corre") if r
        r
      end
    end
  end

  # --- b) Cuadros por segundo ---
  FPS_ABOUT = {
    30 => "Se ve menos suave, pero tu equipo calienta menos y la batería dura más.",
    40 => "Entre 30 y 60. En muchas pantallas se ve menos parejo que con 30.",
    60 => "Los recomendados."
  }.freeze

  def self.fps_index
    fps_limits.index(@fps_limit || 60) || fps_limits.size - 1
  end

  # Lo que dice abajo, según lo que esté elegido
  def self.fps_about
    limit = fps_limits[fps_index]
    text = FPS_ABOUT[limit] || "Se ve más suave, si tu equipo puede. Calienta más y gasta más batería."
    text = "Tu pantalla muestra hasta #{[@screen_hz, 60].max}.#{" Más suave, pero calienta más." if @screen_hz > 60}" if limit == 0
    "#{text}\nLa velocidad del juego no cambia."
  end

  def self.fps_option
    return if @adjusted[:fps_opt]
    return unless defined?(MenuHandlers) && MenuHandlers.respond_to?(:add) && defined?(EnumOption)
    @adjusted[:fps_opt] = true
    MenuHandlers.add(:options_menu, :anil_web_fps, {
      "name"        => "FPS (web)",
      "order"       => 135,
      "type"        => EnumOption,
      "parameters"  => @fps_names,
      "description" => proc { next AnilWeb.fps_about },
      "get_proc"    => proc { next AnilWeb.fps_index },
      "set_proc"    => proc { |value, scene|
        limit = AnilWeb.fps_limits[value]
        next if value == AnilWeb.fps_index
        AnilWeb.fps_limit = limit
        scene.sprites["textbox"].text = AnilWeb.fps_about if scene
      }
    })
    log("opción «FPS (web)» en Opciones: #{@fps_names.join(' · ')}")
  end

  # --- c) Perfil del mapa ---
  # Las partes (eventos, sprites, tiles…) solo se suman si pasaron dentro de un Scene_Map#update que
  # duró un solo cuadro. Mientras hay un mensaje o un menú abierto, Essentials redibuja el mapa por su
  # cuenta (miniupdate) adentro de un Scene_Map#update que dura muchos cuadros: eso no es el costo del
  # mapa (en la v8 se sumaba y las partes daban más que el total).
  @mp = Hash.new(0.0)
  @mp_tmp = nil

  def self.mp_reset
    @mp = Hash.new(0.0)
  end

  def self.mp_add(key, t0, g0)
    tmp = @mp_tmp
    return unless tmp && g0 == @gu
    tmp[key] += wall - t0
  end

  def self.mp_begin
    prev = @mp_tmp
    @mp_tmp = Hash.new(0.0)
    prev
  end

  def self.mp_end(prev, t0, g0)
    tmp = @mp_tmp
    @mp_tmp = prev
    return unless tmp && g0 == @gu
    tmp[:total] += wall - t0
    mp = @mp
    tmp.each { |k, v| mp[k] += v }
    mp[:frames] += 1
  end

  def self.map_profile_flush
    mp = @mp
    st = tiles_stats_take
    return unless mp[:frames] >= 30
    n = mp[:frames]
    ms = ->(k) { mp[k] * 1000 / n }
    rest = [ms.(:total) - ms.(:eventos) - ms.(:jugador) - ms.(:sprites), 0.0].max
    evs = ($game_map.events.size rescue "?")
    tiles = ""
    nt = st.values.sum
    if nt > 0
      pc = ->(k) { st[k] * 100 / nt }
      tiles = format(" · tiles rápidos: %d%% quietos, %d%% moviendo, %d%% completos", pc.(:quieto), pc.(:mover), pc.(:completo))
    end
    nq = respond_to?(:follower_steps_take) ? follower_steps_take : 0
    quick = nq > 0 ? " · pasos de un solo cuadro #{nq}" : ""
    log(format("mapa (ms de Ruby por cuadro): total %.1f · eventos %.1f · sprites %.1f (personajes %.1f · tiles %.1f · " \
               "on_frame_update %.1f) · jugador %.1f · resto %.1f · %s eventos en el mapa · %d cuadros%s%s",
               ms.(:total), ms.(:eventos), ms.(:sprites), ms.(:personajes), ms.(:tiles), ms.(:frame_upd),
               ms.(:jugador), rest, evs, n, tiles, quick))
  ensure
    mp_reset
  end

  def self.timed(klass, meth, key)
    wrap(klass, meth, "prof") do |orig, args, blk|
      g = AnilWeb.gu
      t = AnilWeb.wall
      begin
        __send__(orig, *args, &blk)
      ensure
        AnilWeb.mp_add(key, t, g)
      end
    end
  end

  def self.map_profile
    return if @adjusted[:map_prof]
    return unless defined?(Scene_Map) && Scene_Map.method_defined?(:updateSpritesets) && Scene_Map.method_defined?(:updateMaps)
    @adjusted[:map_prof] = true
    wrap(Scene_Map, :update, "prof") do |orig, args, blk|
      prev = AnilWeb.mp_begin
      g = AnilWeb.gu
      t = AnilWeb.wall
      begin
        __send__(orig, *args, &blk)
      ensure
        AnilWeb.mp_end(prev, t, g)
      end
    end
    timed(Scene_Map, :updateMaps, :eventos)
    timed(Scene_Map, :updateSpritesets, :sprites)
    timed(Spriteset_Map, :update, :personajes) if defined?(Spriteset_Map) && Spriteset_Map.method_defined?(:update)
    timed(Game_Player, :update, :jugador) if defined?(Game_Player)
    timed(TilemapRenderer, :update, :tiles) if defined?(TilemapRenderer)
    if defined?(EventHandlers) && EventHandlers.respond_to?(:trigger)
      wrap(EventHandlers.singleton_class, :trigger, "prof") do |orig, args, blk|
        next __send__(orig, *args, &blk) unless args[0] == :on_frame_update
        g = AnilWeb.gu
        t = AnilWeb.wall
        begin
          __send__(orig, *args, &blk)
        ensure
          AnilWeb.mp_add(:frame_upd, t, g)
        end
      end
    end
    mp_reset
  end
end

# ---------------------------------------------------------------------------------------------
# 13. Tiles del mapa más rápidos (TilemapRenderer#update de Essentials v21.1)
#    En el iPhone el dibujo de los tiles se lleva la mitad del tiempo de Ruby en el mapa: en cada
#    cuadro relee las ~660 casillas visibles del mapa (Table#[]), mueve cada sprite de tile en x, en y
#    (y en z) aunque no haya cambiado, y en los mapas más chicos que la pantalla vuelve a "borrar" los
#    tiles de afuera. Cada una de esas operaciones es una llamada al motor, lenta en la web.
#    Esta versión deja todo exactamente igual, pero se saltea lo que no cambia:
#    - si la pantalla no pasó a otra fila o columna de tiles, el mapa no se modificó (se cuentan las
#      escrituras de Table#[]=) y no hay que redibujar todo, no relee el mapa: solo mueve los sprites;
#    - al moverse cambia solo x o solo y (lo que se movió), y z solo si cambiaron las filas o el puente
#      (z depende de la fila de la pantalla, no de los píxeles);
#    - los tiles de afuera del mapa que ya están borrados no se vuelven a borrar.
#    Solo se activa si esos métodos son los de Essentials v21.1 (se compara su huella con la del texto
#    del juego); si algo falla, vuelve sola a la versión original.
# ---------------------------------------------------------------------------------------------
module AnilWeb
  # Huella (CRC32 del texto, sin espacios al final de cada línea) de los métodos originales.
  # Son iguales en Essentials v21.1 oficial y en Añil v4.14.
  TILEMAP_PRINTS = {
    update: 0x8c8e3f4f,
    check_if_screen_moved: 0x8f3c4378,
    refresh_tile: 0xfc5839ef,
    refresh_tile_bitmap: 0x8f2b274a,
    refresh_tile_src_rect: 0x715904fa,
    refresh_tile_coordinates: 0xedbbcd84,
    refresh_tile_z: 0xd440cd62,
    refresh_tile_frame: 0x5ea7cb46,
  }.freeze
  TILESPRITE_PRINTS = { set_bitmap: 0x4f75bb8b }.freeze

  @table_writes = 0
  @tiles_stats = Hash.new(0)

  class << self
    attr_reader :table_writes
  end

  def self.table_write!
    @table_writes += 1
  end

  def self.tiles_stat(kind)
    @tiles_stats[kind] += 1
  end

  def self.tiles_stats_take
    s = @tiles_stats
    @tiles_stats = Hash.new(0)
    s
  end

  # Huella del texto de un método, buscado en la sección del juego donde quedó definido
  def self.method_print(klass, meth)
    loc = klass.instance_method(meth).source_location
    return nil unless loc
    code = @tilemap_code[loc[0].to_s.b]
    return nil unless code
    lines = code.split("\n", -1)
    first = lines[loc[1] - 1]
    return nil unless first && first =~ /\A(\s*)def\s/
    ind = $1
    out = []
    lines[(loc[1] - 1)..-1].each do |l|
      l = l.rstrip
      out << l
      break if l == "#{ind}end"
    end
    Zlib.crc32(out.join("\n"))
  rescue StandardError
    nil
  end

  # Mismos elementos (objetos idénticos) en el mismo orden
  def self.same_list?(a, b)
    return false unless b && a.size == b.size
    i = 0
    n = a.size
    while i < n
      return false unless a[i].equal?(b[i])
      i += 1
    end
    true
  end

  def self.count_table_writes
    return if Table.method_defined?(:anil_web_tw_set)
    Table.class_eval do
      alias_method :anil_web_tw_set, :[]=
      alias_method :anil_web_tw_resize, :resize
      def []=(*args)
        AnilWeb.table_write!
        anil_web_tw_set(*args)
      end

      def resize(*args)
        AnilWeb.table_write!
        anil_web_tw_resize(*args)
      end
    end
  end

  def self.fast_tiles
    return if @adjusted[:fast_tiles]
    return unless defined?(TilemapRenderer) && defined?(TilemapRenderer::TileSprite) && defined?(Table)
    @adjusted[:fast_tiles] = true
    bad = TILEMAP_PRINTS.reject { |m, crc| TilemapRenderer.method_defined?(m) && method_print(TilemapRenderer, m) == crc }.keys
    bad += TILESPRITE_PRINTS.reject do |m, crc|
      TilemapRenderer::TileSprite.method_defined?(m) && method_print(TilemapRenderer::TileSprite, m) == crc
    end.keys
    unless bad.empty?
      log("tiles: se deja el dibujo original (no es el de Essentials v21.1: #{bad.join(', ')})")
      return
    end
    count_table_writes
    TilemapRenderer.send(:include, FastTiles)
    TilemapRenderer.class_eval do
      alias_method :anil_web_stock_update, :update
      alias_method :update, :anil_web_tiles_update
    end
    log("tiles: dibujo rápido activado (igual al de Essentials v21.1, sin las llamadas al motor que no cambian nada)")
  end

  module FastTiles
    def anil_web_tiles_update
      return anil_web_stock_update if @aw_off
      anil_web_tiles_fast
    rescue StandardError => e
      @aw_off = true
      AnilWeb.log("tiles: error en el dibujo rápido (#{e.class}: #{e.message}); se vuelve al original")
      @need_refresh = true
      anil_web_stock_update
    end

    def anil_web_tiles_fast
      tw = TilemapRenderer::DISPLAY_TILE_WIDTH
      th = TilemapRenderer::DISPLAY_TILE_HEIGHT
      # --- Tono y color: igual que el original ---
      if @old_tone != @tone
        @tiles.each { |col| col.each { |coord| coord.each { |tile| tile.tone = @tone } } }
        @old_tone = @tone.clone
      end
      if @old_color != @color
        @tiles.each { |col| col.each { |coord| coord.each { |tile| tile.color = @color } } }
        @old_color = @color.clone
      end
      @tilesets.update
      @autotiles.update
      do_full_refresh = @need_refresh
      vox = @viewport.ox
      voy = @viewport.oy
      if vox != @old_viewport_ox || voy != @old_viewport_oy
        @old_viewport_ox = vox
        @old_viewport_oy = voy
        do_full_refresh = true
      end
      @screen_moved = false
      @screen_moved_vertically = false
      bridge = $PokemonGlobal.bridge
      bridge_changed = false
      if bridge != @bridge
        @bridge = bridge
        @screen_moved_vertically = true
        bridge_changed = true
      end
      # --- ¿Qué se movió? (check_if_screen_moved rota las columnas/filas de sprites) ---
      col0 = @tiles[0]
      stack0 = col0[0]
      pox0 = @pixel_offset_x
      poy0 = @pixel_offset_y
      do_full_refresh = true if check_if_screen_moved
      col_shift = !@tiles[0].equal?(col0)
      row_shift = !col0[0].equal?(stack0)
      pox = @pixel_offset_x
      poy = @pixel_offset_y
      dx = col_shift || pox != pox0
      dy = row_shift || poy != poy0
      dx = dy = true if @screen_moved && !dx && !dy
      dz = row_shift || bridge_changed
      # --- Zona de la pantalla que cubre cada mapa (igual que el original) ---
      zx = TilemapRenderer::ZOOM_X
      zy = TilemapRenderer::ZOOM_Y
      writes = AnilWeb.table_writes
      ranges = []
      $map_factory.maps.each do |map|
        map_display_x = (map.display_x.to_f / Game_Map::X_SUBPIXELS).round
        map_display_x = ((map_display_x + (Graphics.width / 2)) * zx) - (Graphics.width / 2) if zx != 1
        map_display_y = (map.display_y.to_f / Game_Map::Y_SUBPIXELS).round
        map_display_y = ((map_display_y + (Graphics.height / 2)) * zy) - (Graphics.height / 2) if zy != 1
        map_display_x_tile = map_display_x / tw
        map_display_y_tile = map_display_y / th
        start_x = [-map_display_x_tile, 0].max
        start_y = [-map_display_y_tile, 0].max
        end_x = @tiles_horizontal_count - 1
        end_x = [end_x, map.width - map_display_x_tile - 1].min
        end_y = @tiles_vertical_count - 1
        end_y = [end_y, map.height - map_display_y_tile - 1].min
        next if start_x > end_x || start_y > end_y || end_x < 0 || end_y < 0
        ranges.push(map, map.data, map_display_x_tile, map_display_y_tile, start_x, end_x, start_y, end_y)
      end
      # --- Nada cambió en el mapa ni en qué casilla muestra cada sprite: sin releer el mapa ---
      if !do_full_refresh && !col_shift && !row_shift && !bridge_changed && @aw_ok &&
         writes == @aw_writes && AnilWeb.same_list?(ranges, @aw_ranges)
        if @autotiles.changed
          at = @aw_at
          aid = @aw_aid
          q = 0
          n = at.size
          while q < n
            @autotiles.set_src_rect(at[q], aid[q])
            q += 1
          end
        end
        if dx || dy
          vt = @aw_vt
          vi = @aw_vi
          vj = @aw_vj
          q = 0
          n = vt.size
          while q < n
            tile = vt[q]
            tile.x = (vi[q] * tw) - pox if dx
            tile.y = (vj[q] * th) - poy if dy
            q += 1
          end
        end
        @need_refresh = false
        @autotiles.changed = false
        AnilWeb.tiles_stat(dx || dy ? :mover : :quieto)
        return
      end
      # --- Pasada completa: la misma lógica del original ---
      w = @tiles_horizontal_count
      h = @tiles_vertical_count
      stamp = (@aw_stamp = (@aw_stamp || 0) + 1)
      vis = (@aw_vis ||= Array.new(w * h, 0))
      vt = []
      vi = []
      vj = []
      at = []
      aid = []
      ok = true
      ch = @autotiles.changed
      k = 0
      nr = ranges.size
      while k < nr
        map = ranges[k]
        data = ranges[k + 1]
        mxt = ranges[k + 2]
        myt = ranges[k + 3]
        i = ranges[k + 4]
        end_x = ranges[k + 5]
        start_y = ranges[k + 6]
        end_y = ranges[k + 7]
        k += 8
        while i <= end_x
          tile_x = i + mxt
          col = @tiles[i]
          x = (i * tw) - pox
          j = start_y
          while j <= end_y
            tile_y = j + myt
            coord = col[j]
            layer = 0
            nl = coord.size
            while layer < nl
              tile = coord[layer]
              tile_id = data[tile_x, tile_y, layer]
              if do_full_refresh || tile.need_refresh || tile.tile_id != tile_id
                refresh_tile(tile, i, j, map, layer, tile_id)
              else
                @autotiles.set_src_rect(tile, tile_id) if tile.animated && ch
                tile.x = x if dx
                tile.y = (j * th) - poy if dy
                refresh_tile_z(tile, map, j, layer, tile_id) if dz
              end
              vt << tile
              vi << i
              vj << j
              if tile.animated
                at << tile
                aid << tile_id
              end
              layer += 1
            end
            idx = (i * h) + j
            ok = false if vis[idx] == stamp   # dos mapas en la misma casilla: no usar el atajo
            vis[idx] = stamp
            j += 1
          end
          i += 1
        end
      end
      # --- Tiles fuera de los mapas: se borran (si ya están borrados, no hace falta) ---
      i = 0
      while i < w
        col = @tiles[i]
        base = i * h
        j = 0
        while j < h
          unless vis[base + j] == stamp
            col[j].each do |tile|
              next if tile.need_refresh == true && tile.tile_id == 0 && tile.filename == "" &&
                      tile.is_autotile == false && tile.animated == false && tile.priority == 0 &&
                      tile.shows_reflection == false && tile.bridge == false
              tile.set_bitmap("", 0, false, false, 0, nil)
              tile.shows_reflection = false
              tile.bridge           = false
            end
          end
          j += 1
        end
        i += 1
      end
      @need_refresh = false
      @autotiles.changed = false
      @aw_ok = ok
      @aw_writes = writes
      @aw_ranges = ranges
      @aw_vt = vt
      @aw_vi = vi
      @aw_vj = vj
      @aw_at = at
      @aw_aid = aid
      AnilWeb.tiles_stat(:completo)
    end
  end
end

# ---------------------------------------------------------------------------------------------
# 14. Tirones: en qué se fue el tiempo de un cuadro largo
#     Entre dos Graphics.update se cuentan y cronometran las cosas que pueden tardar (leer datos con
#     load_data, cargar imágenes de archivos, preparar un mapa, crear los sprites de un mapa, cargar
#     tilesets, empezar música, limpiar la memoria de Ruby, excepciones). Si el cuadro tardó más de
#     100 ms sin estar dibujando (no cuentan las transiciones ni Graphics.wait), lo anota en el log:
#     «tirón de 553 ms en Scene_Map: Game_Map#setup 1 (200 ms) · imágenes 25 (180 ms) · …».
#     Lo de adentro también cuenta en lo de afuera (Game_Map#setup incluye su load_data).
#     Como mucho una línea por segundo y 80 por sesión. Solo mide: no cambia nada del juego.
# ---------------------------------------------------------------------------------------------
module AnilWeb
  LF_NAMES = {
    mapas: "cambio de mapa ($map_factory)", setup: "Game_Map#setup",
    spriteset: "Spriteset_Map.new", spriteset_fuera: "Spriteset_Map#dispose", personajes: "Sprite_Character.new",
    eventos: "Game_Event.new", tiles: "tiles (cargar tileset/autotiles)", datos: "load_data", imagenes: "imágenes",
    audio: "audio (empezar música/sonido)", imagenes_cache: "imágenes del caché (lab)",
    cache_clear: "RPG::Cache.clear (limpieza de memoria forzada)",
    paso: "paso del jugador (pbOnStepTaken)", salvaje: "aparece un salvaje visible (pbSpawnOnStepTaken)",
    salvaje_crear: "crear el salvaje (pbGenerateWildPokemon)", salvaje_evento: "evento del salvaje (spawnPokeEvent)",
    grito: "grito en el mapa", animacion: "animación en el mapa (addUserAnimation)", pokemon_nuevo: "Pokemon.new",
    sonido: "sonido (Audio.se_play)", captura: "captura de pantalla (Graphics.snap_to_bitmap)",
    intro_combate: "entrada al combate (pbBattleAnimation)", combate_espera: "pbSceneStandby",
    combate_salvaje: "preparar combate salvaje (WildBattle)", combate_entrenador: "preparar combate con entrenador (TrainerBattle)",
    entrenador: "cargar entrenador (pbLoadTrainer)", combate_crear: "Battle.new", combate_escena: "escena del combate (pbStartBattle)",
    equipo: "abrir el equipo (PokemonParty_Scene)", equipo_panel: "paneles del equipo (PokemonPartyPanel.new)"
  }.freeze
  # Más cosas a medir (si el juego las tiene; solo medir): [clase o módulo, método, clave, ¿del módulo?, ¿con detalle?]
  # Todas cuentan solo el tiempo del cuadro en que se mide: si adentro hay un Graphics.update (escenas, combates),
  # solo lo que pasó después del último; y sin las transiciones (Graphics.transition) de adentro.
  LF_MORE = [
    ["Object", :pbOnStepTaken, :paso], ["Object", :pbSpawnOnStepTaken, :salvaje],
    ["Object", :pbGenerateWildPokemon, :salvaje_crear], ["Game_Map", :spawnPokeEvent, :salvaje_evento],
    ["Object", :pbPlayCryOnOverworld, :grito], ["Spriteset_Map", :addUserAnimation, :animacion],
    ["Pokemon", :initialize, :pokemon_nuevo, false, true], ["Audio", :se_play, :sonido, true, true],
    ["Graphics", :snap_to_bitmap, :captura, true], ["Object", :pbBattleAnimation, :intro_combate],
    ["Object", :pbSceneStandby, :combate_espera], ["WildBattle", :start_core, :combate_salvaje, true],
    ["TrainerBattle", :start_core, :combate_entrenador, true], ["Object", :pbLoadTrainer, :entrenador],
    ["Battle", :initialize, :combate_crear], ["Battle::Scene", :pbStartBattle, :combate_escena],
    ["PokemonParty_Scene", :pbStartScene, :equipo], ["PokemonPartyPanel", :initialize, :equipo_panel]
  ].freeze
  LF_MAX = 80
  @lf_last = nil
  @lf_fc = nil
  @lf_gc = nil
  @lf_gct = nil
  @lf_rz = 0
  @lf_n = 0
  @lf_skip = 0
  @lf_t = 0.0
  @lf_seq = 0       # cuántos Graphics.update van (para lo medido que tiene cuadros adentro)
  @lf_trm = 0.0     # transiciones acumuladas al terminar el último Graphics.update
  @lf_alloc = nil   # objetos creados por Ruby hasta el último Graphics.update

  # Cuadros por segundo del juego (los cuadros de una transición o Graphics.wait se dibujan a ese ritmo)
  def self.lf_rate
    r = (Graphics.frame_rate rescue 60).to_f
    r > 0 ? r : 60.0
  end

  def self.gc_time
    GC.stat(:time)
  rescue StandardError
    0
  end

  # Después de cada Graphics.update: si el cuadro fue largo, anota lo que pasó; empieza el próximo
  def self.lf_end(t1, t2, fc1, fc2, tr = 0.0)
    last = @lf_last
    between = @lf_fc ? fc1 - @lf_fc : 0
    gc = GC.count
    gct = gc_time
    gcm = gc_major_count
    rz = @pr ? @pr[:raises] : 0
    gc_watch_tick(t2) if @gc_watch
    alloc = gc_alloc
    bmp = bmp_take
    if last && (gap = t2 - last - tr) > LONG_FRAME && gap - (between.clamp(0, 600) / lf_rate) > LONG_FRAME
      if @lf_n < LF_MAX && t2 - @lf_t >= 1.0
        lf_log(gap, t2 - t1, gc - (@lf_gc || gc), gct - (@lf_gct || gct), rz - @lf_rz, gcm - (@lf_gcm || gcm),
               @lf_alloc ? alloc - @lf_alloc : 0, bmp)
        @lf_n += 1
        @lf_t = t2
      else
        @lf_skip += 1
      end
    end
    @lf.clear unless @lf.empty?
    @lf_last = t2
    @lf_seq += 1
    @lf_trm = @trans_cum
    @lf_alloc = alloc
    @lf_fc = fc2
    @lf_gc = gc
    @lf_gct = gct
    @lf_gcm = gcm
    @lf_rz = rz
  rescue StandardError
    @lf.clear
  end

  def self.gc_alloc
    GC.stat(:total_allocated_objects)
  rescue StandardError
    0
  end

  # GC completas (marcan toda la memoria: las largas); el resto son las rápidas (solo los objetos nuevos)
  def self.gc_major_count
    GC.stat(:major_gc_count)
  rescue StandardError
    0
  end

  def self.lf_log(gap, engine, ngc, gc_ms, raises, nmajor = 0, alloc = 0, bmp = nil)
    items = @lf.map do |k, (n, secs, det)|
      d = det ? ", #{{ imagenes: 'última ', datos: 'último ', setup: 'mapa ', sonido: 'último ' }[k]}#{short(det.to_s, 60)}" : ""
      name = LF_NAMES[k] || (k.to_s.start_with?("on_") ? "evento #{k}" : k)
      [secs, format("%s %d (%.0f ms%s)", name, n, secs * 1000, d)]
    end
    # En la web Ruby no puede medir cuánto tarda el GC (GC.stat(:time) queda en 0): entonces solo cuántas veces
    gct = gc_ms > 0 ? format("limpieza de memoria de Ruby (GC) %d (%d ms)", ngc, gc_ms) : "limpieza de memoria de Ruby (GC) #{ngc}"
    gct += " (#{nmajor} completa#{nmajor == 1 ? '' : 's'})" if nmajor > 0
    items << [gc_ms / 1000.0, gct] if ngc > 0
    items << [0, "excepciones #{raises}"] if raises > 0
    items = items.sort_by { |x| -x[0] }.map { |x| x[1] }
    extra = []
    extra << format("Ruby creó %d mil objetos", (alloc / 1000.0).round) if alloc >= 1000
    extra << format("bitmaps nuevos %d (%.2f Mpx)", bmp[0], bmp[1] / 1e6) if bmp && bmp[0] > 0
    scene = ($scene ? $scene.class.name : "sin escena") rescue "?"
    what = items.empty? ? "nada de lo que se mide (Ruby del juego)" : items.first(9).join(" · ")
    what += " · " + extra.join(" · ") unless extra.empty?
    more = @lf_skip > 0 ? " · (+#{@lf_skip} tirones sin anotar)" : ""
    @lf_skip = 0
    log(format("tirón de %.0f ms en %s%s (motor %.0f ms): %s%s", gap * 1000, scene, map_tag(","), engine * 1000, what, more))
  end

  def self.lf_timed(klass, meth, key, detail = nil)
    wrap(klass, meth, "lf") do |orig, args, blk|
      t = AnilWeb.wall
      seq = AnilWeb.lf_seq
      tr = AnilWeb.trans_cum
      begin
        __send__(orig, *args, &blk)
      ensure
        AnilWeb.lf_done(key, t, seq, tr, detail && args[0])
      end
    end
  end

  def self.lf_seq
    @lf_seq
  end

  # Solo lo del cuadro actual: si en el medio hubo Graphics.update, desde el último; sin las transiciones de adentro
  def self.lf_done(key, t, seq, tr, det)
    now = wall
    if seq != @lf_seq && @lf_last
      t = @lf_last
      tr = @lf_trm
    end
    dt = now - t - (@trans_cum - tr)
    lf_add(key, dt > 0 ? dt : 0.0, det)
  end

  def self.lf_const(name)
    name.split("::").inject(Object) { |m, c| m.const_defined?(c, false) ? m.const_get(c, false) : (return nil) }
  end

  def self.lf_more
    LF_MORE.each do |cname, meth, key, single, det|
      mod = lf_const(cname)
      next unless mod.is_a?(Module)
      if single
        lf_timed(mod.singleton_class, meth, key, det) if mod.respond_to?(meth, true)
      elsif mod.method_defined?(meth) || mod.private_method_defined?(meth)
        lf_timed(mod, meth, key, det)
      end
    end
    # Los eventos de Essentials (EventHandlers.trigger), cada uno por su nombre (lo de los plugins adentro)
    if defined?(EventHandlers) && EventHandlers.respond_to?(:trigger)
      wrap(EventHandlers.singleton_class, :trigger, "lf") do |orig, args, blk|
        t = AnilWeb.wall
        seq = AnilWeb.lf_seq
        tr = AnilWeb.trans_cum
        begin
          __send__(orig, *args, &blk)
        ensure
          AnilWeb.lf_done(args[0], t, seq, tr, nil) if args[0].is_a?(Symbol)
        end
      end
    end
  end

  def self.long_frames
    lf_timed(Game_Map, :setup, :setup, true) if defined?(Game_Map) && Game_Map.method_defined?(:setup)
    if defined?(PokemonMapFactory)
      %i[setup setMapChanged].each { |m| lf_timed(PokemonMapFactory, m, :mapas) if PokemonMapFactory.method_defined?(m) }
    end
    if defined?(Spriteset_Map)
      lf_timed(Spriteset_Map, :initialize, :spriteset)
      lf_timed(Spriteset_Map, :dispose, :spriteset_fuera) if Spriteset_Map.method_defined?(:dispose)
    end
    lf_timed(Sprite_Character, :initialize, :personajes) if defined?(Sprite_Character)
    lf_timed(Game_Event, :initialize, :eventos) if defined?(Game_Event)
    if defined?(TilemapRenderer)
      %i[add_tileset add_autotile add_extra_autotiles].each do |m|
        lf_timed(TilemapRenderer, m, :tiles) if TilemapRenderer.method_defined?(m)
      end
    end
    if defined?(Audio)
      %i[bgm_play bgs_play me_play].each do |m|
        lf_timed(Audio.singleton_class, m, :audio, true) if Audio.respond_to?(m)
      end
    end
    lf_more
  end
end

# ---------------------------------------------------------------------------------------------
# 15. El Pokémon que te sigue no se queda atrás con el turbo
#    Essentials mueve a los acompañantes (Game_Player#update) solo si al final del cuadro el
#    jugador "se está moviendo" y recién empezó el paso. Añil corre a velocidad 5,5: un paso dura
#    0,044 s del juego, y con el turbo x2,5 son 17,7 ms reales, apenas más que un cuadro a 60 Hz.
#    En escritorio el cuadro dura 16,7 ms justos y el paso ocupa dos cuadros. En la web el tiempo
#    de cada cuadro varía (16-18 ms, o 33 ms en un cuadro doble): cuando pasa de 17,7 ms el paso
#    empieza y termina en el mismo cuadro, el jugador ya no "se está moviendo" y el acompañante no
#    recibe la orden de seguirlo. Corriendo con turbo se quedaba quieto hasta que el jugador
#    caminaba (los pasos de caminar duran varios cuadros).
#    Arreglo: si en este Game_Player#update empezó un paso (increase_steps) que ya terminó, justo
#    antes de actualizar a los acompañantes se hace lo mismo que Essentials hace con un paso que
#    sigue en curso: move_followers, y los acompañantes ocultos tras cruzar una puerta vuelven a
#    verse. La velocidad del jugador no cambia. Con pasos que duran más de un cuadro no hace nada.
# ---------------------------------------------------------------------------------------------
module AnilWeb
  @fs_n = 0 # pasos de un solo cuadro en que se movió a los acompañantes (va en la línea «mapa»)
  @fs_step = nil
  class << self
    attr_accessor :fs_step
  end

  def self.follower_steps_take
    n = @fs_n
    @fs_n = 0
    n
  end

  def self.follower_quick_step(factory, player)
    @fs_n += 1
    factory.move_followers
    # (lo mismo que hace Game_FollowerFactory#update cuando el jugador se está moviendo)
    if defined?($PokemonGlobal) && $PokemonGlobal.respond_to?(:followers)
      events = factory.instance_variable_get(:@events)
      $PokemonGlobal.followers.each_with_index do |follower, i|
        next unless follower.respond_to?(:invisible_after_transfer) && follower.invisible_after_transfer
        follower.invisible_after_transfer = false
        event = events && events[i]
        event.turn_towards_leader(player) if event.respond_to?(:turn_towards_leader)
      end
    end
    log_once(:quick_step, "acompañante: el jugador dio un paso entero en un solo cuadro (turbo); el Pokémon que lo sigue lo sigue igual")
  end

  def self.follower_steps
    return if @adjusted[:follower_steps]
    return unless defined?(Game_Player) && defined?(Game_FollowerFactory)
    return unless Game_Player.method_defined?(:update) && Game_Player.method_defined?(:increase_steps) &&
                  Game_FollowerFactory.method_defined?(:update) && Game_FollowerFactory.method_defined?(:move_followers)
    @adjusted[:follower_steps] = true
    # AnilWeb.fs_step: nil fuera de Game_Player#update; false adentro; true si ahí empezó un paso.
    # Se guarda en este módulo y no en el jugador, para no agregar nada a la partida guardada.
    ok = wrap(Game_Player, :increase_steps, "acomp") do |orig, args, blk|
      AnilWeb.fs_step = true if AnilWeb.fs_step == false
      __send__(orig, *args, &blk)
    end
    ok &&= wrap(Game_Player, :update, "acomp") do |orig, args, blk|
      prev = AnilWeb.fs_step
      AnilWeb.fs_step = false
      begin
        __send__(orig, *args, &blk)
      ensure
        AnilWeb.fs_step = prev
      end
    end
    ok &&= wrap(Game_FollowerFactory, :update, "acomp") do |orig, args, blk|
      pl = $game_player
      if AnilWeb.fs_step == true && pl && !pl.moving? && !pl.jumping? &&
         !($game_temp.respond_to?(:in_menu) && $game_temp.in_menu)
        AnilWeb.fs_step = false
        AnilWeb.follower_quick_step(self, pl)
      end
      __send__(orig, *args, &blk)
    end
    log("acompañante: sigue al jugador también cuando un paso entero dura un solo cuadro (turbo)") if ok
  end
end

# ---------------------------------------------------------------------------------------------
# 16. LABORATORIO (anil-web-lab): optimizaciones con interruptor
#     La página agrega al principio de este archivo `AnilWebLab::OPTS` con los interruptores elegidos (panel
#     «🧪 Laboratorio» o play.html?lab=gc:full,img:0). Sin OPTS (o con el valor «como antes») todo queda igual
#     que en la versión original. Ninguna cambia la lógica del juego ni las partidas guardadas.
#     a) gc: RPG::Cache.clear de mkxp-z es `@cache = {}; GC.start`, y Essentials lo llama al cambiar de mapa por
#        una puerta (Scene_Map#transfer_player) y antes de cada combate (pbSceneStandby). GC.start es una
#        limpieza de memoria COMPLETA y de una sola vez: con todos los datos del juego en memoria, en el iPhone
#        es una pausa de 1-2 s. Con gc=inc la misma limpieza completa se reparte en los cuadros siguientes
#        (GC.start(immediate_mark: false, immediate_sweep: false)); con gc=rapida solo la limpieza rápida de los
#        objetos nuevos (GC.start(full_mark: false)); con gc=no no se fuerza (Ruby limpia cuando le hace falta). El caché se vacía igual. Solo se cambia el GC.start que se llama DENTRO de
#        RPG::Cache.clear (si un script del juego redefine clear, se respeta todo lo demás que haga).
#        Log: «laboratorio gc=…: RPG::Cache.clear N ms …» y, con inc, en cuántos cuadros terminó la limpieza.
#     b) img: caché de imágenes ya leídas. Bitmap.new("Graphics/…") lee el archivo y decodifica el PNG cada
#        vez, y en la web es lento (overlay_lv.png de la Mochila, TurboN del cartel del turbo, los Pokémon
#        salvajes visibles, los tiles y personajes al volver a un mapa después de RPG::Cache.clear). Con el
#        caché, la segunda vez el Bitmap se crea del mismo tamaño y se le copia en la GPU la imagen ya leída
#        (blt sin mezcla sobre un Bitmap recién creado = copia exacta, píxel por píxel, también el alfa; el
#        motor lo deja en el mismo estado que uno leído del archivo). Cada Bitmap.new sigue dando un Bitmap
#        nuevo e independiente: el juego lo puede dibujar, cambiar o liberar como siempre. Solo archivos de
#        "Graphics/", sin animación (GIF), ni "mega" (más grandes que la textura máxima), ni alta resolución.
#        Tope: img megapíxeles en total (se descartan las menos usadas); una sola imagen, hasta 1/4 del tope.
#        Log cada 10 s (si hubo actividad): aciertos, lecturas, tiempo de cada una y ahorro estimado.
#     c) pre: precalentar los efectos de dibujo. La primera vez que el motor dibuja un efecto (tono, color, mezcla
#        suma/resta, transición…) el navegador prepara su programa de la GPU y ese cuadro tarda mucho más (en el banco:
#        tono +36 ms, tono de viewport +39 ms, transición +120 ms): pasa en el primer combate. Con pre=1, en el primer
#        cuadro del juego se dibujan una vez esos efectos SIN que se vea nada: sprites con píxeles 100 % transparentes,
#        un viewport de 1×1 píxel con un tono casi nulo, y una transición de la pantalla a sí misma (2 cuadros).
#        Log: «laboratorio pre=1: efectos precalentados en N ms».
#     d) tiles: guardar el tileset y los autotiles del mapa anterior (ver la sección d más abajo).
#     e) oscuro: los círculos de luz de la oscuridad de los mapas oscuros (DarknessSprite#drawCircle) con las
#        mismas llamadas a fill_rect pero sin rehacer las cuentas (ver la sección e más abajo). Log cada 10 s (si
#        hubo): «laboratorio oscuro=1: círculos de luz rápidos N (x ms c/u) · originales M (y ms c/u)».
#     f) eventos: en mapas con muchos eventos (Ciudad Celeste, Túnel Roca) cuatro atajos con el mismo resultado:
#        sombras de Overworld Shadows EX que quedan ocultas, huellas de Marin sin huellas, escaleras laterales
#        de Marin y personajes ocultos (flechas de salida lejos) sin recalcular lo que no se ve (ver la sección f
#        más abajo). Log: «laboratorio eventos=1: …» al activarse; el tiempo se compara
#        en la línea «mapa (ms de Ruby por cuadro)» (eventos, personajes).
#     g) aleatorio: con el randomizer de Añil, el movimiento al azar que se le sortea a cada Pokémon (random_move,
#        ~15-20 por especie nueva: cada salvaje visible de una especie que todavía no salió) sale de la misma lista
#        y con el mismo sorteo, pero la lista se arma una vez en lugar de recorrer los ~900 movimientos (y crear
#        miles de textos) en cada sorteo (ver la sección g más abajo). Log cada 10 s (si hubo): «laboratorio
#        aleatorio=1: movimientos al azar N (x ms c/u) · listas armadas M · originales K (y ms c/u)»; con
#        aleatorio=0 la misma línea solo con los originales.
#     h) pokedex: la página de datos de la Pokédex ([MUI] Pokedex Data Page) arma sus listas recorriendo las 1519
#        especies y, por cada una, la Pokédex entera (1027) hasta 3 veces: 2,4-3,6 s por especie en el iPhone.
#        Con pokedex=1 se sabe de una vez qué especies están en la Pokédex y se ordena por posición (mismas
#        listas, comprobado con su huella). Log: «laboratorio pokedex=1: listas de la página de datos N (x ms c/u)».
#     i) especies: NO es una optimización, es un cambio del juego pedido por el usuario: con el randomizer, todas
#        las especies desde el principio (sin el rango de estadísticas por medallas de «Randomizar progresivo»),
#        mismas generaciones, mismos niveles. especies=0 = como el juego. Log: «laboratorio especies=1: …».
#     j) rutas: se recuerda qué imágenes y sonidos del juego existen (pbResolveBitmap, RTP.exists?, RTP.getPath:
#        abren el archivo o lo buscan con varias extensiones, ~5 ms en la compu); se olvida todo si el juego
#        escribe o borra un archivo. Log: «laboratorio rutas=1: … ya buscados N · buscados en el disco M (x ms c/u)
#        · ahorro estimado Y ms».
#     k) mochila: los 6 paneles del equipo y la lista de objetos de la mochila solo se vuelven a dibujar si algo
#        de lo que muestran cambió (mismo dibujo, comprobado píxel a píxel). Log: «laboratorio mochila=1: paneles
#        … sin volver a dibujar N · dibujados M · lista … sin volver a dibujar K · dibujada L».
# ---------------------------------------------------------------------------------------------
module AnilWebLab
  OPTS = {}.freeze unless const_defined?(:OPTS, false)

  def self.opt(key, default)
    v = OPTS[key.to_s]
    v.nil? || v.to_s.empty? ? default : v.to_s
  end
end

module AnilWeb
  # --- a) gc ---
  LAB_GC_MODES = %w[full inc rapida no].freeze
  @gc_mode = (m = AnilWebLab.opt(:gc, "full"); LAB_GC_MODES.include?(m) ? m : "full")
  @gc_in_clear = nil # modo mientras corre RPG::Cache.clear (el GC.start de adentro usa este modo)
  @gc_clears = 0
  @gc_watch = nil
  class << self
    attr_accessor :gc_mode
    attr_reader :gc_in_clear
  end

  def self.gc_state
    GC.latest_gc_info(:state)
  rescue StandardError
    nil
  end

  # GC.start de adentro de RPG::Cache.clear, según el modo
  def self.gc_start_lab(orig, kw)
    case @gc_in_clear
    when "inc" then GC.__send__(orig, full_mark: true, immediate_mark: false, immediate_sweep: false)
    when "rapida" then GC.__send__(orig, full_mark: false, immediate_mark: true, immediate_sweep: false)
    when "no" then nil
    else GC.__send__(orig, **kw)
    end
  end

  def self.gc_clear_wrapped(cache, orig, args, blk, mode = nil)
    mode ||= @gc_mode
    t = wall
    c0 = GC.count
    m0 = gc_major_count
    prev = @gc_in_clear
    @gc_in_clear = mode
    begin
      cache.__send__(orig, *args, &blk)
    ensure
      @gc_in_clear = prev
      dt = wall - t
      @gc_clears += 1
      lf_add(:cache_clear, dt, mode)
      st = gc_state
      if mode == "inc" && st && st != :none
        @gc_watch = { t: t, dt: dt, frames: 0, n: @gc_clears }
      elsif @gc_clears <= 40
        log(format("laboratorio gc=%s: RPG::Cache.clear %.0f ms (GC %d, completas %d)%s", mode, dt * 1000,
                   GC.count - c0, gc_major_count - m0, mode == "no" ? " · sin forzar la limpieza" : ""))
      end
    end
  end

  # Con gc=inc: en qué cuadro terminó la limpieza repartida (se mira en cada Graphics.update, sección 14)
  def self.gc_watch_tick(t)
    w = @gc_watch
    w[:frames] += 1
    st = gc_state
    return unless st.nil? || st == :none || w[:frames] >= 600
    @gc_watch = nil
    return if w[:n] > 40
    log(format("laboratorio gc=inc: RPG::Cache.clear %.0f ms · la limpieza completa terminó %d cuadros después (%.0f ms)%s",
               w[:dt] * 1000, w[:frames], (t - w[:t]) * 1000, st.nil? || st == :none ? "" : " (sigue: #{st})"))
  rescue StandardError
    @gc_watch = nil
  end

  # GC.start con palabras clave (full_mark:…): no sirve AnilWeb.wrap (pasa todo como argumentos sueltos)
  def self.lab_gc_wrap_start
    return if @adjusted[:lab_gc_start]
    @adjusted[:lab_gc_start] = true
    class << GC
      alias_method(:anil_web_lab_start, :start) unless method_defined?(:anil_web_lab_start)
      def start(**kw)
        return AnilWeb.gc_start_lab(:anil_web_lab_start, kw) if AnilWeb.gc_in_clear
        anil_web_lab_start(**kw)
      end
    end
  end

  # (en ADJUSTMENTS: los scripts del juego ya cargaron; si uno redefine RPG::Cache.clear después, se vuelve a envolver)
  def self.lab_gc
    return unless defined?(RPG::Cache) && RPG::Cache.respond_to?(:clear)
    sc = RPG::Cache.singleton_class
    cur = sc.instance_method(:clear)
    return if @gc_clear_um && cur == @gc_clear_um
    lab_gc_wrap_start
    @gc_wraps = (@gc_wraps || 0) + 1
    tag = @gc_wraps == 1 ? "lab" : "lab#{@gc_wraps}"
    ok = wrap(sc, :clear, tag) do |orig, args, blk|
      AnilWeb.gc_clear_wrapped(self, orig, args, blk)
    end
    @gc_clear_um = sc.instance_method(:clear)
    why = { "full" => "limpieza completa de una vez, como antes", "inc" => "limpieza completa repartida en varios cuadros",
            "rapida" => "solo la limpieza rápida de los objetos nuevos", "no" => "sin forzar la limpieza" }[@gc_mode]
    log("laboratorio gc=#{@gc_mode}: RPG::Cache.clear medido (#{why})") if ok && @gc_wraps == 1
  end

  # --- b) img ---
  IMG_MPX = [AnilWebLab.opt(:img, "0").to_f, 0.0].max
  IMG_BUDGET = (IMG_MPX * 1_000_000).to_i
  IMG_MAX_ONE = IMG_BUDGET / 4
  @img_on = IMG_BUDGET > 0 && defined?(Bitmap) && Bitmap.method_defined?(:blt)
  @img = {} # clave => [copia, píxeles, ms de la lectura]; orden = menos usada primero
  @img_px = 0
  @img_st = Hash.new(0)
  IMG_BLT = (Bitmap.instance_method(:blt) rescue nil) # (el de mkxp-z, aunque un script lo redefina después)
  IMG_COPY = (Bitmap.instance_method(:initialize_copy) rescue nil)
  IMG_FREE = (Bitmap.instance_method(:dispose) rescue nil) # (el de BitmapWrapper cuenta cuántos la usan)
  @img_on &&= !(IMG_BLT && IMG_COPY && IMG_FREE).nil?

  def self.img_key(path)
    k = path.tr("\\", "/")
    k =~ /\Agraphics\//i ? k : nil
  end

  # Imagen que el caché no guarda: animada, "mega" (sin textura) o con versión de alta resolución
  def self.img_plain?(b)
    return false if b.respond_to?(:animated?) && b.animated?
    return false if b.respond_to?(:mega?) && b.mega?
    return false if b.respond_to?(:hires) && b.hires
    true
  rescue StandardError
    false
  end

  # Devuelve :hit si inicializó bmp con la copia del caché; :miss si lo leyó del archivo (y lo guardó o no)
  def self.img_init(bmp, path)
    key = img_key(path) or return nil
    if (e = @img.delete(key))
      src = e[0]
      if !src.disposed?
        @img[key] = e
        if bmp.instance_of?(src.class)
          img_copy(bmp, src)
        else
          bmp.__send__(:anil_web_initialize, src.width, src.height)
          IMG_BLT.bind_call(bmp, 0, 0, src, src.rect)
        end
        @img_st[:hit] += 1
        @img_st[:saved] += e[2]
        @img_st[:last_hit] = key
        return :hit
      end
      @img_px -= e[1]
    end
    t = wall
    bmp.__send__(:anil_web_initialize, path)
    dt = wall - t
    img_store(key, bmp, dt)
    :miss
  end

  # Una copia así recuerda de qué archivo salió: si el navegador le corta los gráficos al juego, el motor la vuelve a cargar sola
  # (online-redraw.rb). Pegada con blt sobre una en blanco se perdería.
  def self.img_copy(bmp, src)
    IMG_COPY.bind_call(bmp, src)
    bmp.font = Font.new
    bmp
  end

  def self.img_store(key, bmp, dt)
    px = bmp.width * bmp.height
    if px > IMG_MAX_ONE || !img_plain?(bmp)
      @img_st[:skip] += 1
      return
    end
    @img[key] = [img_copy(bmp.class.allocate, bmp), px, dt]
    @img_px += px
    while @img_px > IMG_BUDGET && (old = @img.shift)
      @img_px -= old[1][1]
      IMG_FREE.bind_call(old[1][0]) unless old[1][0].disposed?
      @img_st[:evict] += 1
    end
  rescue StandardError => e
    @img_st[:err] += 1
    log_once("img_store:#{e.class}", "laboratorio img: no se pudo guardar en el caché (#{e.class}: #{e.message}); se sigue sin caché para esa imagen")
  end

  def self.img_done(how, dt, path)
    if how == :hit
      @img_st[:t_hit] += dt
      lf_add(:imagenes_cache, dt, path)
    else
      if how == :miss
        @img_st[:miss] += 1
        @img_st[:t_miss] += dt
      end
      lf_add(:imagenes, dt, path)
    end
  end

  def self.img_clear
    @img.each_value { |e| IMG_FREE.bind_call(e[0]) unless e[0].disposed? }
    @img.clear
    @img_px = 0
  end

  def self.img_stats
    @img_st.dup.merge(entries: @img.size, px: @img_px)
  end

  # Cada 10 s con la línea «FPS» (si hubo actividad)
  def self.lab_flush
    tiles_flush if TILES_KEEP > 0
    dark_flush if DARK_ON
    rand_flush
    dex_flush if DEX_ON
    species_flush if SPECIES_ON
    paths_flush if PATHS_ON
    bag_flush if BAG_ON
    st = @img_st
    n = st[:hit] + st[:miss]
    return if n.zero?
    log(format("laboratorio img=%s: %d imágenes del caché (%.1f ms c/u) · %d leídas del archivo (%.1f ms c/u) · " \
               "ahorro estimado %.0f ms · en caché %d imágenes, %.1f de %.0f Mpx%s%s",
               AnilWebLab.opt(:img, "0"), st[:hit], st[:hit] > 0 ? st[:t_hit] * 1000 / st[:hit] : 0,
               st[:miss], st[:miss] > 0 ? st[:t_miss] * 1000 / st[:miss] : 0,
               [st[:saved] - st[:t_hit], 0].max * 1000, @img.size, @img_px / 1e6, IMG_MPX,
               st[:evict] > 0 ? " · descartadas #{st[:evict]}" : "", st[:skip] > 0 ? " · sin guardar #{st[:skip]}" : ""))
    @img_st = Hash.new(0)
  rescue StandardError
    @img_st = Hash.new(0)
  end

  # --- d) tiles ---
  TILES_KEEP = [[AnilWebLab.opt(:tiles, "0").to_i, 0].max, 4].min
  TILES_KEEP_AUTO = TILES_KEEP * 16 # autotiles (chicos): los de los últimos mapas
  # :t (tilesets) / :a (autotiles) => { archivo => [bitmap listo, wraps, duración de cuadro] }; el más viejo primero
  @tiles_park = { t: {}, a: {} }
  @tiles_st = Hash.new(0)

  # Al cambiar de mapa primero se saca lo del mapa que se deja y después se pide lo del nuevo: por eso se guarda
  # uno más (el que se acaba de sacar) y recién cuando hay que leer uno del archivo se deja la lista en TILES_KEEP.
  # Así tiles=1 sirve para ir y volver (casa ↔ pueblo): además del tileset en uso queda uno guardado.
  def self.tiles_keep(kind)
    kind == :t ? TILES_KEEP : TILES_KEEP_AUTO
  end

  def self.tiles_trim(kind, keep)
    h = @tiles_park[kind]
    while h.size > keep && (o = h.shift)
      o[1][0].dispose unless o[1][0].disposed?
    end
  end

  def self.tiles_park(kind, file, bmp, wraps, dur, ckey = nil)
    h = @tiles_park[kind]
    old = h.delete(file)
    old[0].dispose if old && !old[0].equal?(bmp) && !old[0].disposed?
    h[file] = [bmp, wraps, dur, ckey]
    tiles_trim(kind, tiles_keep(kind) + (kind == :t ? 1 : 16))
  end

  def self.tiles_unpark(kind, file)
    e = @tiles_park[kind].delete(file)
    return nil unless e
    return e unless e[0].disposed? || (kind == :a && e[2].nil?)
    e[0].dispose unless e[0].disposed?
    nil
  end

  def self.tiles_note(kind, how, dt, file)
    @tiles_st[:"#{kind}_#{how}"] += 1
    @tiles_st[:"#{kind}_t_#{how}"] += dt
    return unless kind == :t && @tiles_st[:logs] < 40
    @tiles_st[:logs] += 1
    log(format("laboratorio tiles=%d: tileset «%s» %s en %.0f ms (guardados %d)", TILES_KEEP, short(file.to_s, 40),
               how == :hit ? "reutilizado" : "leído del archivo", dt * 1000, @tiles_park[:t].size))
  end

  def self.tiles_flush
    st = @tiles_st
    if (st[:a_hit] + st[:a_miss]).positive?
      log(format("laboratorio tiles=%d: autotiles reutilizados %d (%.1f ms c/u) · armados de nuevo %d (%.1f ms c/u) · guardados %d",
                 TILES_KEEP, st[:a_hit], st[:a_hit] > 0 ? st[:a_t_hit] * 1000 / st[:a_hit] : 0,
                 st[:a_miss], st[:a_miss] > 0 ? st[:a_t_miss] * 1000 / st[:a_miss] : 0, @tiles_park[:a].size))
      %i[a_hit a_miss a_t_hit a_t_miss].each { |k| st.delete(k) }
    end
    return if (st[:x_hit] + st[:x_cut] + st[:x_miss]).zero?
    each_ms = ->(k) { st[:"x_#{k}"] > 0 ? st[:"x_t_#{k}"] * 1000 / st[:"x_#{k}"] : 0 }
    log(format("laboratorio tiles=%d: tiles de eventos (rocas, árboles…) copiados %d (%.1f ms c/u) · recortados del mapa %d " \
               "(%.1f ms c/u) · leyendo el tileset %d (%.1f ms c/u) · tileset guardado devuelto al caché de imágenes %d · " \
               "guardados %d", TILES_KEEP, st[:x_hit], each_ms.(:hit), st[:x_cut], each_ms.(:cut), st[:x_miss],
               each_ms.(:miss), st[:t_recache], @tilex.size))
    %i[x_hit x_cut x_miss x_t_hit x_t_cut x_t_miss t_recache].each { |k| st.delete(k) }
  end

  # Clave con la que Essentials guarda el tileset en RPG::Cache (pbGetTileset → AnimatedBitmap → load_bitmap)
  def self.tiles_cache_key(file)
    parts = ("Graphics/Tilesets/" + file).split(/[\\\/]/)
    name = parts.pop
    parts.join("/") + "/" + name.to_s
  end

  # El tileset que estaba en RPG::Cache al guardarlo vuelve a quedar ahí al reutilizarlo (como si se hubiera leído
  # del archivo): los eventos con gráfico de tile (pbGetTileBitmap) lo buscan en RPG::Cache y, si no está, leen
  # el tileset entero del archivo otra vez (y lo liberan enseguida: uno por cada tile distinto del mapa).
  def self.tiles_recache(key, bmp)
    return unless key && defined?(RPG::Cache) && RPG::Cache.respond_to?(:fromCache) && RPG::Cache.respond_to?(:setKey)
    return if bmp.disposed? || RPG::Cache.fromCache(key)
    RPG::Cache.setKey(key, bmp)
    @tiles_st[:t_recache] += 1
  rescue StandardError
    nil
  end

  def self.tiles_cached_key(file, bmp)
    return nil unless defined?(RPG::Cache) && RPG::Cache.respond_to?(:fromCache)
    key = tiles_cache_key(file)
    RPG::Cache.fromCache(key).equal?(bmp) ? key : nil
  rescue StandardError
    nil
  end

  # --- d') tiles de eventos: RPG::Cache.tileEx (pbGetTileBitmap: eventos con gráfico de tile y sus sombras) ---
  # Cada tile se recorta del tileset y se guarda en RPG::Cache hasta el próximo RPG::Cache.clear (cada puerta y
  # cada combate). Después, para volver a recortarlo, Essentials lee el tileset entero del archivo (87-450 ms en el
  # iPhone en Monte Moon). Con tiles≥1 se guarda aparte una copia de cada tile ya recortado (con su tono) y, si
  # RPG::Cache no lo tiene, se arma igual que el original (BitmapWrapper nuevo del mismo tamaño + blt sin mezcla =
  # copia exacta) sin leer el tileset. El tile del tileset no cambia nunca: el resultado es el mismo.
  TILEX_MAX = 400
  @tilex = {}

  def self.tilex_key(args)
    return nil unless args.size.between?(3, 5)
    filename, tile_id, hue, width, height = args
    width = 1 if args.size < 4
    height = 1 if args.size < 5
    return nil unless filename.is_a?(String) && tile_id.is_a?(Integer) && hue.is_a?(Integer) &&
                      width.is_a?(Integer) && height.is_a?(Integer) && width.between?(1, 16) && height.between?(1, 16)
    [filename, tile_id, hue, width, height]
  end

  def self.tilex_copy(key)
    e = @tilex.delete(key)
    return nil unless e
    if e[0].disposed?
      return nil
    end
    @tilex[key] = e # (el más usado al final)
    ret = e[1].new(32 * key[3], 32 * key[4])
    IMG_BLT.bind_call(ret, 0, 0, e[0], e[0].rect)
    ret
  end

  def self.tilex_store(key, ret)
    return unless ret.is_a?(Bitmap) && !ret.disposed? && ret.width == 32 * key[3] && ret.height == 32 * key[4]
    copy = Bitmap.new(ret.width, ret.height)
    IMG_BLT.bind_call(copy, 0, 0, ret, ret.rect)
    old = @tilex.delete(key)
    old[0].dispose if old && !old[0].disposed?
    @tilex[key] = [copy, ret.class]
    while @tilex.size > TILEX_MAX && (o = @tilex.shift)
      o[1][0].dispose unless o[1][0].disposed?
    end
  rescue StandardError => e
    log_once("tilex_store:#{e.class}", "laboratorio tiles: no se pudo guardar un tile de evento (#{e.class}: #{e.message})")
  end

  # Lo guardado que no sale directo de un archivo, porque quedó en blanco (online-redraw.rb)
  def self.forget_pictures
    [*@tiles_park.values, @tilex].each do |h|
      h.each_value { |e| e[0].dispose unless e[0].disposed? }
      h.clear
    end
  end

  # El tileset ya está en la memoria (es el que dibuja el mapa, o el guardado al cambiar de mapa): devuelve ese
  # Bitmap y si está partido en columnas, o nil si no hay ninguno.
  def self.tilex_sheet(file)
    r = $scene.respond_to?(:map_renderer) ? $scene.map_renderer : nil
    set = r && !r.disposed? ? r.tilesets : nil
    if set.instance_of?(TilemapRenderer::TilesetBitmaps) && (b = set[file]) && !b.disposed?
      return [b, set.instance_variable_get(:@bitmap_wraps)[file]]
    end
    e = @tiles_park[:t][file]
    e && !e[0].disposed? ? [e[0], e[1]] : nil
  end

  # Un tile que todavía no se recortó nunca: se saca de ese Bitmap en vez de leer otra vez el tileset entero del
  # archivo. (La primera vez que se entraba al laboratorio del profesor se leía seis veces seguidas, una por cada
  # tile distinto: 0,5-0,7 s de tirón en el iPhone y en la PC.) Un tileset más alto que la textura más grande está
  # partido en columnas (TilesetWrapper): el tile se busca en la suya, como en TilesetBitmaps#set_src_rect. Son
  # copias exactas del mismo archivo; si el tile cae entre dos columnas o fuera del dibujo, va por el original.
  def self.tilex_cut(key)
    file, id, hue, w, h = key
    return nil if id < 384
    bmp, wraps = tilex_sheet(file)
    return nil unless bmp
    x = ((id - 384) % 8) * 32
    y = (((id - 384) / 8) - h + 1) * 32
    return nil if y < 0 || x + 32 * w > 256
    if wraps
      col = y / bmp.height
      return nil if (y + 32 * h - 1) / bmp.height != col || (col + 1) * 256 > bmp.width
      x += col * 256
      y -= col * bmp.height
    elsif bmp.width != 256 || y + 32 * h > bmp.height
      return nil
    end
    ret = BitmapWrapper.new(32 * w, 32 * h)
    IMG_BLT.bind_call(ret, 0, 0, bmp, Rect.new(x, y, 32 * w, 32 * h))
    ret.hue_change(hue) if hue != 0
    ret
  end

  def self.tilex_note(how, dt)
    @tiles_st[:"x_#{how}"] += 1
    @tiles_st[:"x_t_#{how}"] += dt
  end

  def self.lab_tilex
    return if TILES_KEEP <= 0 || @adjusted[:lab_tilex] || IMG_BLT.nil?
    return unless defined?(RPG::Cache) && RPG::Cache.respond_to?(:tileEx) &&
                  RPG::Cache.respond_to?(:fromCache) && RPG::Cache.respond_to?(:setKey)
    @adjusted[:lab_tilex] = true
    wrap(RPG::Cache.singleton_class, :tileEx, "lab") do |orig, args, blk|
      key = AnilWeb.tilex_key(args)
      next __send__(orig, *args, &blk) if key.nil? || fromCache(key)
      t = AnilWeb.wall
      ret = (AnilWeb.tilex_copy(key) rescue nil)
      if ret
        setKey(key, ret)
        AnilWeb.tilex_note(:hit, AnilWeb.wall - t)
        next ret
      end
      ret = (AnilWeb.tilex_cut(key) rescue nil)
      if ret
        setKey(key, ret)
        AnilWeb.tilex_store(key, ret)
        AnilWeb.tilex_note(:cut, AnilWeb.wall - t)
        next ret
      end
      ret = __send__(orig, *args, &blk)
      AnilWeb.tilex_store(key, ret)
      AnilWeb.tilex_note(:miss, AnilWeb.wall - t)
      ret
    end
    log("laboratorio tiles=#{TILES_KEEP}: los tiles de eventos se copian de los ya recortados o del tileset del mapa " \
        "(sin volver a leer el archivo)")
  end

  # TilemapRenderer::TilesetBitmaps y AutotileBitmaps (los tilesets reacomodados y los autotiles expandidos del
  # mapa): al sacar uno que nadie más usa, en vez de liberarlo se guarda; si el mapa siguiente lo pide, se usa ese
  # mismo Bitmap (ya leído y armado, lo mismo que saldría de nuevo del archivo) y el resto del estado se arma igual
  # que en el original (mismo orden de asignaciones). El contenido de esos Bitmaps no se modifica después de armarlos.
  def self.lab_tiles
    return if TILES_KEEP <= 0 || @adjusted[:lab_tiles]
    return unless defined?(TilemapRenderer::TilesetBitmaps) && defined?(TilemapRenderer::AutotileBitmaps)
    tk = TilemapRenderer::TilesetBitmaps
    ak = TilemapRenderer::AutotileBitmaps
    return unless tk.method_defined?(:add) && tk.method_defined?(:remove) && ak.method_defined?(:add)
    @adjusted[:lab_tiles] = true
    wrap(tk, :remove, "lab") do |orig, args, blk|
      f = args[0]
      kind = if instance_of?(TilemapRenderer::TilesetBitmaps) then :t
             elsif instance_of?(TilemapRenderer::AutotileBitmaps) then :a
             end
      bm = kind && f && @bitmaps.is_a?(Hash) ? @bitmaps[f] : nil
      if bm && @load_counts.is_a?(Hash) && @load_counts[f] == 1 && !bm.disposed?
        dur = kind == :a ? @frame_durations[f] : nil
        ckey = kind == :t && !@bitmap_wraps[f] ? AnilWeb.tiles_cached_key(f, bm) : nil
        @bitmaps.delete(f)
        w = @bitmap_wraps.delete(f)
        @load_counts.delete(f)
        AnilWeb.tiles_park(kind, f, bm, w, dur, ckey)
        next nil
      end
      __send__(orig, *args, &blk)
    end
    wrap(tk, :add, "lab") do |orig, args, blk|
      f = args[0]
      t = AnilWeb.wall
      mine = instance_of?(TilemapRenderer::TilesetBitmaps) && f.is_a?(String) && !f.empty? && !@bitmaps[f]
      if mine && (e = AnilWeb.tiles_unpark(:t, f))
        AnilWeb.tiles_recache(e[3], e[0])
        self[f] = e[0]
        @bitmap_wraps[f] = e[1]
        @load_counts[f] = 1
        AnilWeb.tiles_note(:t, :hit, AnilWeb.wall - t, f)
        next nil
      end
      AnilWeb.tiles_trim(:t, TILES_KEEP) if mine
      r = __send__(orig, *args, &blk)
      AnilWeb.tiles_note(:t, :miss, AnilWeb.wall - t, f) if mine
      r
    end
    # Otra etiqueta: AutotileBitmaps hereda de TilesetBitmaps el alias anil_web_lab_add y wrap lo saltearía
    wrap(ak, :add, "labauto") do |orig, args, blk|
      f = args[0]
      t = AnilWeb.wall
      mine = instance_of?(TilemapRenderer::AutotileBitmaps) && f.is_a?(String) && !f.empty? && !@bitmaps[f]
      if mine && (e = AnilWeb.tiles_unpark(:a, f))
        @bitmap_wraps[f] = false
        @frame_durations[f] = e[2]
        self[f] = e[0]
        @bitmap_wraps[f] = e[1]
        @load_counts[f] = 1
        AnilWeb.tiles_note(:a, :hit, AnilWeb.wall - t, f)
        next nil
      end
      AnilWeb.tiles_trim(:a, TILES_KEEP_AUTO) if mine
      r = __send__(orig, *args, &blk)
      AnilWeb.tiles_note(:a, :miss, AnilWeb.wall - t, f) if mine
      r
    end
    log("laboratorio tiles=#{TILES_KEEP}: además del mapa actual se guardan #{TILES_KEEP} tileset(s) y sus autotiles de mapas anteriores")
  end

  # --- e) oscuro: la oscuridad de los mapas oscuros (plugin «Caruban's Dynamic Darkness», DarknessSprite) ---
  # DarknessSprite#refresh redibuja su máscara entera cada vez que la luz «respira» (unas 6 veces por segundo) y en
  # cada paso. Casi todo el tiempo se va en drawCircle: por cada columna de 2 píxeles de cada círculo de luz (3
  # tonos por luz) hace una raíz cuadrada, varias cuentas en Ruby, un Color.new y un fill_rect (~1300 por vez en el
  # Túnel Roca). Con oscuro=1, drawCircle (solo el círculo entero, dir 0) se hace con las mismas llamadas a
  # fill_rect, con los mismos números y en el mismo orden, pero con las alturas de cada radio ya calculadas (la
  # misma raíz, redondeada igual, guardada por radio) y un solo Color por tono (fill_rect copia el color; nadie más
  # lo ve). Se activa solo si el drawCircle del juego da exactamente lo mismo: o es el de Añil (misma huella del
  # código compilado), o la primera vez que se llama se comparan las dos versiones, llamada por llamada, en ~70
  # casos (bordes de la pantalla, radios chicos y grandes); si algo difiere, queda el original.
  DARK_ON = AnilWebLab.opt(:oscuro, "0") != "0"
  DARK_PRINTS = %w[dde51309].freeze # huella del drawCircle de Añil (Caruban's Dynamic Darkness 1.2.1 modificado)
  DARK_RMAX = 2048

  @dark_tbl = {}
  @dark_col = {}
  @dark_ok = nil # nil: sin decidir · true: versión rápida · false: el original
  @dark_st = Hash.new(0)

  # Alturas de las columnas de un círculo de radio r (índice: distancia al centro + r), redondeadas como drawCircle
  def self.dark_tbl(r)
    @dark_tbl[r] ||= begin
      t = Array.new(2 * r + 1)
      (-r..r).each do |dx|
        d = Math.sqrt(r * r - dx * dx).to_i
        d += 1 if d.odd?
        t[dx + r] = d
      end
      t.freeze
    end
  end

  def self.dark_color(alpha)
    @dark_col.clear if @dark_col.size > 64
    @dark_col[alpha] ||= Color.new(0, 0, 0, alpha)
  end

  # drawCircle(cx, cy, numfades, i, cradius) con dir 0, sobre bmp (mismas llamadas que el original)
  def self.dark_fast(bmp, cx, cy, numfades, i, cradius)
    alpha = pbGetDarknessOpacity.to_f * (numfades - i) / numfades
    c = dark_color(alpha)
    t = dark_tbl(cradius)
    gh = Graphics.height
    j = cx - cradius
    j = 0 if j < 0
    x_end = cx + cradius
    gw = Graphics.width
    x_end = gw if x_end > gw
    while j <= x_end
      d = t[j - cx + cradius]
      y0 = cy - d
      y0 = 0 if y0 < 0
      y1 = cy + d
      y1 = gh if y1 > gh
      h = y1 - y0
      bmp.fill_rect(j, y0, 2, h, c) if h > 0
      j += 2
    end
    nil
  end

  # Anota los fill_rect (con los números del color) en vez de dibujarlos: para comparar las dos versiones
  class DarkCheck
    attr_reader :ops

    def initialize
      @ops = []
    end

    def fill_rect(*a)
      raise ArgumentError, "fill_rect con #{a.size} argumentos" unless a.size == 5
      c = a[4]
      @ops << [a[0], a[1], a[2], a[3], c.red, c.green, c.blue, c.alpha]
      nil
    end
  end

  def self.dark_args?(args)
    return false unless args.size == 5 || (args.size == 6 && (args[5].nil? || args[5] == 0))
    cr = args[4]
    args[0].is_a?(Integer) && args[1].is_a?(Integer) && args[2].is_a?(Integer) && args[3].is_a?(Integer) &&
      cr.is_a?(Integer) && cr > 0 && cr <= DARK_RMAX && args[2] > 0
  end

  # ¿El drawCircle del juego (meth) da lo mismo que la versión rápida? Llamada por llamada, en varios casos.
  def self.dark_same?(spr, meth, args)
    cx, cy, nf, i, cr = args
    gw = Graphics.width
    gh = Graphics.height
    pos = [[cx, cy], [0, 0], [1, 1], [gw / 2, gh / 2], [gw - 1, gh - 1], [gw + 5, gh / 2], [-5, gh / 2], [gw / 2 + 1, gh + 3]]
    casos = []
    [cr, 1, 2, 5, 64, 201].uniq.each { |r| pos.each { |x, y| [i, 1, nf - 1].uniq.select(&:positive?).each { |f| casos << [x, y, nf, f, r] } } }
    real = spr.instance_variable_get(:@darkness)
    a = DarkCheck.new
    b = DarkCheck.new
    begin
      casos.each do |c|
        spr.instance_variable_set(:@darkness, a)
        spr.__send__(meth, *c)
        dark_fast(b, *c)
      end
    ensure
      spr.instance_variable_set(:@darkness, real)
    end
    return [true, casos.size, a.ops.size] if a.ops == b.ops
    [false, casos.size, a.ops.size]
  end

  def self.dark_circle(spr, orig, args, blk)
    if @dark_ok && blk.nil? && dark_args?(args)
      t = wall
      dark_fast(spr.instance_variable_get(:@darkness), *args.first(5))
      @dark_st[:n] += 1
      @dark_st[:t] += wall - t
      return nil
    end
    if @dark_ok.nil? && blk.nil? && dark_args?(args)
      t = wall
      @dark_ok = false
      begin
        ok, n, nops = dark_same?(spr, orig, args)
        @dark_ok = ok
        log(format("laboratorio oscuro=1: %s (comparadas %d llamadas, %d fill_rect, en %.0f ms)",
                   ok ? "drawCircle comprobado: igual a la versión rápida, activada" : "drawCircle distinto: queda el original",
                   n, nops, (wall - t) * 1000))
      rescue StandardError => e
        log("laboratorio oscuro=1: no se pudo comprobar drawCircle (#{e.class}: #{e.message.to_s[0, 100]}); queda el original")
      end
      return dark_circle(spr, orig, args, blk) if @dark_ok
    end
    t = wall
    r = spr.__send__(orig, *args, &blk)
    @dark_st[:no] += 1
    @dark_st[:t_no] += wall - t
    r
  end

  def self.dark_print
    require "zlib"
    txt = RubyVM::InstructionSequence.of(::DarknessSprite.instance_method(:drawCircle)).disasm
    Zlib.crc32(txt.gsub(/#<ISeq:([^@>]*)@[^>]*>/, '#<ISeq:\1>').gsub(/\(\s*\d+\)/, "")).to_s(16)
  rescue Exception => e # (sin RubyVM o sin Zlib: se compara en la primera llamada)
    "?#{e.class}"
  end

  def self.dark_flush
    st = @dark_st
    return if (st[:n] + st[:no]).zero?
    log(format("laboratorio oscuro=1: círculos de luz rápidos %d (%.2f ms c/u) · originales %d (%.2f ms c/u)",
               st[:n], st[:n] > 0 ? st[:t] * 1000 / st[:n] : 0, st[:no], st[:no] > 0 ? st[:t_no] * 1000 / st[:no] : 0))
    @dark_st = Hash.new(0)
  end

  def self.lab_dark
    return if !DARK_ON || @adjusted[:lab_dark]
    return unless defined?(::DarknessSprite) && ::DarknessSprite.is_a?(Class) && ::DarknessSprite.method_defined?(:drawCircle)
    @adjusted[:lab_dark] = true
    prms = ::DarknessSprite.instance_method(:drawCircle).parameters.map(&:first)
    unless prms == %i[req req req req req opt]
      log("laboratorio oscuro=1: DarknessSprite#drawCircle con otros parámetros (#{prms.inspect}): queda el original")
      return
    end
    huella = dark_print
    @dark_ok = true if DARK_PRINTS.include?(huella)
    wrap(::DarknessSprite, :drawCircle, "lab") do |orig, args, blk|
      AnilWeb.dark_circle(self, orig, args, blk)
    end
    log("laboratorio oscuro=1: círculos de luz de la oscuridad más rápidos (mismo dibujo) · huella #{huella} " \
        "(#{@dark_ok ? 'la de Añil' : 'se compara en la primera llamada'})")
  end

  # --- f) eventos: mapas con muchos eventos (Ciudad Celeste 112, Túnel Roca 143) ---
  # Essentials actualiza todos los eventos en cada cuadro (una vez que un evento se actualizó, `should_update?`
  # sigue dando true), y Añil le suma por evento sombras, huellas y escaleras. Siete atajos con el mismo resultado,
  # cada uno solo si el código del juego es exactamente el de Añil (misma huella del código compilado, también de
  # los métodos de los que depende); si no, queda el original (4 a 7 están contados en cada módulo):
  # 1) Sprite_OWShadow#update (Overworld Shadows EX): cuando la sombra va a quedar oculta (el personaje está
  #    oculto o no lleva sombra: eventos sin gráfico, flechas de salida, puertas…, ~95 de 112 en Celeste), el
  #    original le pone 9 propiedades a un sprite oculto y después lo oculta; acá solo se oculta (y se sigue
  #    animando su imagen). Lo que no se cambió no se ve mientras está oculta, y el cuadro en que vuelve a verse
  #    pasa por el original, que se las pone todas antes de mostrarla. Si el personaje está en una escalera lateral
  #    (screen_y_ground de Marin cambia cosas) o saltando, se usa el original.
  # 2) Sprite_Character#update_footsteps (Marin's Footprints): sin huellas a la vista no hace nada (el original
  #    recorre una lista vacía y la compacta), dos veces por evento y por cuadro.
  # 3) Game_Event#mss_check_events (Marin Side Stairs): cada evento compara su casilla con todas las escaleras
  #    laterales del mapa (34 en el Túnel Roca) recalculando en cada vuelta lo que no cambia (si está en una
  #    escalera y su casilla); acá se calcula una vez. Mismas comparaciones con cada escalera, mismo resultado.
  EV_ON = AnilWebLab.opt(:eventos, "0") != "0"
  EV_PRINTS = {
    "Sprite_OWShadow#update" => %w[cbb47de], "Game_Character#screen_y_ground" => %w[e9d568fe],
    "Game_Character#screen_z" => %w[c56bd81b], "Game_Character#on_stair?" => %w[d14b6163],
    "Game_Character#shows_shadow?" => %w[de849daa], "Sprite_OWShadow#jump_sprite" => %w[d5d38f1],
    "Sprite_Character#update_footsteps" => %w[d104c155], "Game_Event#mss_check_events" => %w[259bf1],
    "Sprite_Character#shadow_update" => %w[793c6942], "RPG::Sprite#x=" => %w[67a2db3],
    "RPG::Sprite#y=" => %w[50ce9656], "Game_Character#screen_x" => %w[a930d860],
    "Game_Character#screen_y" => %w[bdc7a82b], "Game_Character#jumping?" => %w[9de316b4],
    "Game_Character#bob_height" => %w[ee157f50], "Game_Character#x_offset" => %w[75e4034a],
    "Game_Character#y_offset" => %w[52ffc0bd], "Game_Character#pattern" => %w[nativo],
    "Game_Character#direction" => %w[nativo], "Game_Character#opacity" => %w[nativo],
    "Game_Character#blend_type" => %w[nativo], "Game_Character#transparent" => %w[nativo],
    "AnimatedBitmap#bitmap" => %w[46cf0e6], "AnimatedBitmap#length" => %w[f8cd8837],
    "AnimatedBitmap#update" => %w[f85f3e3f], "Game_Character#animation_id" => %w[nativo],
    "Game_Character#at_coordinate?" => %w[64a6810c], "Game_Character#bush_depth" => %w[961969d2],
    "Game_Character#character_hue" => %w[nativo], "Game_Character#character_name" => %w[nativo],
    "Game_Character#height" => %w[nativo], "Game_Character#lock?" => %w[c3f278e8],
    "Game_Character#map" => %w[7ec584e9], "Game_Character#moving?" => %w[d6f9fa53],
    "Game_Character#pattern_update_speed" => %w[7f45f92f], "Game_Character#stair_moving?" => %w[803da7fe],
    "Game_Character#stair_screen_y_ground" => %w[8c0e576], "Game_Character#stair_update" => %w[eed94ad2],
    "Game_Character#stair_update_pattern" => %w[4b1167aa], "Game_Character#tile_id" => %w[nativo],
    "Game_Character#update" => %w[8e56576d], "Game_Character#update_command" => %w[3e1975c9],
    "Game_Character#update_command_new" => %w[249521ff], "Game_Character#update_pattern" => %w[7c78c3d],
    "Game_Character#update_stop" => %w[fdd0ade7], "Game_Character#width" => %w[nativo],
    "Game_Character#x" => %w[nativo], "Game_Character#y" => %w[nativo], "Game_Event#_update_lens" => %w[1e2d63aa],
    "Game_Event#check_event_trigger_auto" => %w[13fa9425], "Game_Event#is_stair_event?" => %w[707ab4be],
    "Game_Event#name" => %w[14af2558], "Game_Event#should_update?" => %w[2165dfcb],
    "Game_Event#stair_ceta" => %w[41b006ff], "Game_Event#update" => %w[ef5f88c0], "Game_Map#update" => %w[46140754],
    "Object#pbDayNightTint" => %w[4ca55cb6], "RPG::Sprite#update" => %w[edfba8d2],
    "Sprite_Character#__ow_shadow__update" => %w[c8c1aead], "Sprite_Character#footsteps_update" => %w[b27446b0],
    "Sprite_Character#refresh_graphic" => %w[bca3ff1c], "Sprite_Character#rockclimb_update" => %w[86656387],
    "Sprite_Character#update" => %w[e0d8daa1], "Sprite_Character#visible=" => %w[c27bb052],
    "GifBitmap#update" => %w[e713e3d9], "GifBitmap#length" => %w[e72fefb0],
    "PngAnimatedBitmap#update" => %w[a31acd5], "PngAnimatedBitmap#length" => %w[c355c8c1]
  }.freeze
  # Parte: [métodos que se cambian (o clase, si solo hace falta sumarle algo) y módulo con el atajo, código del que depende]
  EV_PARTS = {
    sombras: [{ "Sprite_OWShadow#update" => :Shadow },
              %w[Sprite_OWShadow#update Sprite_OWShadow#jump_sprite Game_Character#screen_y_ground Game_Character#screen_z
                 Game_Character#on_stair? Game_Character#shows_shadow?]],
    huellas: [{ "Sprite_Character#update_footsteps" => :Steps }, %w[Sprite_Character#update_footsteps]],
    escaleras: [{ "Game_Event#mss_check_events" => :Stairs }, %w[Game_Event#mss_check_events Game_Character#on_stair?]],
    ocultos: [{ "Sprite_Character#shadow_update" => :Hidden },
              %w[Sprite_Character#shadow_update RPG::Sprite#x= RPG::Sprite#y= Game_Character#screen_x
                 Game_Character#screen_y Game_Character#screen_z Game_Character#screen_y_ground Game_Character#on_stair?
                 Game_Character#jumping? Game_Character#bob_height Game_Character#x_offset Game_Character#y_offset
                 Game_Character#pattern Game_Character#direction Game_Character#opacity Game_Character#blend_type
                 Game_Character#transparent]],
    quietos: [{ "Game_Map#update" => :Tour, "Game_Event#update" => :Rest },
              %w[Game_Map#update Game_Event#update Game_Event#_update_lens Game_Character#update Game_Character#stair_update
                 Game_Character#update_command Game_Character#update_command_new Game_Character#update_stop
                 Game_Character#update_pattern Game_Character#stair_update_pattern Game_Character#pattern_update_speed
                 Game_Character#moving? Game_Character#stair_moving? Game_Character#jumping? Game_Character#lock?
                 Game_Character#at_coordinate? Game_Event#name Game_Event#should_update? Game_Event#is_stair_event?
                 Game_Event#check_event_trigger_auto Game_Event#stair_ceta Game_Event#mss_check_events
                 Game_Character#on_stair?]],
    dibujos: [{ "Spriteset_Map#update" => :View, "Sprite_Character#update" => :Still, "Game_Event" => :Look,
                "Sprite_OWShadow" => :Shade },
              %w[Sprite_Character#update Sprite_Character#rockclimb_update Sprite_Character#footsteps_update
                 Sprite_Character#__ow_shadow__update Sprite_Character#shadow_update Sprite_Character#refresh_graphic
                 Sprite_Character#visible= Sprite_Character#update_footsteps RPG::Sprite#update RPG::Sprite#x=
                 RPG::Sprite#y= Sprite_OWShadow#update AnimatedBitmap#update AnimatedBitmap#bitmap AnimatedBitmap#length
                 GifBitmap#update GifBitmap#length PngAnimatedBitmap#update PngAnimatedBitmap#length
                 Game_Event#should_update? Game_Character#screen_x Game_Character#screen_y Game_Character#screen_z
                 Game_Character#screen_y_ground Game_Character#stair_screen_y_ground Game_Character#x_offset
                 Game_Character#y_offset Game_Character#bob_height Game_Character#bush_depth Game_Character#jumping?
                 Game_Character#on_stair? Game_Character#shows_shadow? Game_Character#x Game_Character#y
                 Game_Character#width Game_Character#height Game_Character#pattern Game_Character#direction
                 Game_Character#character_name Game_Character#character_hue Game_Character#tile_id Game_Character#opacity
                 Game_Character#blend_type Game_Character#transparent Game_Character#animation_id Game_Character#map
                 Object#pbDayNightTint]],
    nombres: [{ "Game_Character#shows_shadow?" => :Listed }, %w[Game_Character#shows_shadow?]]
  }.freeze

  # Huella del código compilado de un método (sin rutas ni números de línea): la misma en cualquier copia del
  # mismo código; cambia si cambia una sola instrucción.
  def self.code_print(klass, meth)
    require "zlib"
    iseq = RubyVM::InstructionSequence.of(klass.instance_method(meth))
    return "nativo" unless iseq   # attr_reader/attr_accessor o método del motor: no tiene código Ruby
    txt = iseq.disasm
    Zlib.crc32(txt.gsub(/#<ISeq:([^@>]*)@[^>]*>/, '#<ISeq:\1>').gsub(/\(\s*\d+\)/, "")).to_s(16)
  rescue Exception => e
    "?#{e.class}"
  end

  # Solo personajes cuya clase usa los mismos screen_z, screen_y_ground, on_stair?, shows_shadow? y jumping? que
  # Game_Character (los revisados con su huella): eventos y Pokémon salvajes visibles. El jugador y el Pokémon
  # que te sigue tienen su propio screen_z y siempre pasan por el original.
  EV_PLAIN = {}
  EV_PLAIN_METHODS = %i[screen_z screen_y_ground on_stair? shows_shadow? jumping?].freeze
  EV_PLAIN_SPR = {}
  EV_PLAIN_SPR_METHODS = %i[screen_x screen_y screen_z screen_y_ground on_stair? jumping? bob_height x_offset
                            y_offset].freeze
  # Lectores simples (attr_reader): pueden estar redefinidos en otra clase (Lens of truth vuelve a declarar
  # opacity en Game_Event) mientras sigan siendo lectores sin código Ruby.
  EV_PLAIN_SPR_READERS = %i[pattern direction opacity blend_type transparent animation_id].freeze
  def self.ev_same_methods?(klass, list)
    list.all? { |m| (klass.instance_method(m).owner == ::Game_Character.instance_method(m).owner rescue false) }
  end
  def self.ev_plain?(klass)
    r = EV_PLAIN[klass]
    return r unless r.nil?
    EV_PLAIN[klass] = ev_same_methods?(klass, EV_PLAIN_METHODS)
  end
  def self.ev_plain_spr?(klass)
    r = EV_PLAIN_SPR[klass]
    return r unless r.nil?
    EV_PLAIN_SPR[klass] = ev_same_methods?(klass, EV_PLAIN_SPR_METHODS) &&
                          EV_PLAIN_SPR_READERS.all? { |m| code_print(klass, m) == "nativo" }
  end

  # Eventos comunes: los que usan los métodos y los lectores de Game_Event (revisados con su huella). Los que siguen al
  # jugador, no.
  EV_PLAIN_EVENT_METHODS = %i[update update_command update_command_new update_stop update_pattern pattern_update_speed moving?
                              lock? at_coordinate? name should_update? is_stair_event? check_event_trigger_auto
                              mss_check_events bush_depth shows_shadow? map].freeze
  EV_PLAIN_EVENT_READERS = %i[x y width height tile_id character_name character_hue].freeze
  EV_PLAIN_EVENT = Hash.new do |h, klass|
    h[klass] = klass <= ::Game_Event && !(klass <= ::Game_Follower) && ev_plain_spr?(klass) &&
               EV_PLAIN_EVENT_METHODS.all? { |m| klass.instance_method(m).owner == ::Game_Event.instance_method(m).owner } &&
               EV_PLAIN_EVENT_READERS.all? { |m| code_print(klass, m) == "nativo" }
  end.compare_by_identity

  module EvFast
    module Shadow
      def anil_web_fast_update
        return if disposed? || !$scene.is_a?(Scene_Map)
        ev = @event
        unless @sprite.nil? || !AnilWeb.ev_plain?(ev.class) || ev.jumping? || ev.on_stair? ||
               (@rsprite.visible && ev.shows_shadow?)
          @ow_shadow_bitmap.update
          @sprite.visible = false
          return
        end
        anil_web_lab_update
      end
    end

    module Steps
      def anil_web_fast_update_footsteps
        s = @steps
        return nil if s.is_a?(Array) && s.empty?
        anil_web_lab_update_footsteps
      end
    end

    module Stairs
      def anil_web_fast_mss_check_events
        return if !($game_map && $game_map.events)
        return if self.is_stair_event?
        map_id = $game_map.map_id
        side_stairs = $game_map.side_stairs[map_id]
        return if side_stairs.nil?
        # (el original pregunta on_stair? y recalcula la casilla en cada vuelta; nada de la vuelta los cambia)
        return side_stairs if side_stairs.empty? || on_stair?
        rx = (@real_x / Game_Map::REAL_RES_X).round
        ry = nil
        for event in side_stairs
          if rx == event.x && (ry ||= (@real_y / Game_Map::REAL_RES_Y).round) == event.y
            if event.is_stair_event?
              next if $game_player.x == event.x && $game_player.y == event.y
              self.slope(*event.get_stair_data)
              return
            end
          end
        end
      end
    end

    # 4) Sprite_Character (la actualización de base, la de 0066, que las demás capas llaman shadow_update): un
    #    personaje oculto (transparent: flechas de salida lejos del jugador, ~47 en Celeste) queda invisible igual;
    #    acá no se le recalculan posición, recorte, origen, z, opacidad ni mezcla, que no se ven. Todo lo demás
    #    se hace igual y en el mismo orden (animación del sprite, gráfico, imagen, visible = false, bob_height).
    #    El cuadro en que vuelve a verse pasa por el original, que se las pone todas antes de mostrarlo. Con
    #    reflejo, base de surf, animaciones, salto o escalera lateral se usa el original.
    module Hidden
      RPG_UPDATE = []   # RPG::Sprite#update (se llena al instalar; acá no sirve super por el alias)
      def anil_web_fast_shadow_update
        ch = @character
        return if ch.is_a?(Game_Event) && !ch.should_update?
        unless ch && ch.transparent && @reflection.nil? && @surfbase.nil? && ch.animation_id == 0 &&
               @animations.empty? && @loopAnimations.empty? && AnilWeb.ev_plain_spr?(ch.class) &&
               !ch.jumping? && !ch.on_stair?
          return anil_web_lab_shadow_update
        end
        RPG_UPDATE[0].bind_call(self)
        refresh_graphic
        return if !@charbitmap
        @charbitmap.update if @charbitmapAnimated
        bushdepth = ch.bush_depth
        if bushdepth == 0
          self.bitmap = (@charbitmapAnimated) ? @charbitmap.bitmap : @charbitmap
        else
          @bushbitmap = BushBitmap.new(@charbitmap, (@tile_id >= 384), bushdepth) if !@bushbitmap
          self.bitmap = @bushbitmap.bitmap
        end
        self.visible = false
        ch.bob_height if @tile_id == 0
        nil
      end
    end

    # Para 6): la sombra de un personaje quieto
    module Shade
      def anil_web_still? = !@disposed && !@sprite.nil? && @ow_shadow_bitmap.length == 1

      def anil_web_visible? = @sprite.visible

      # Lugar que ocupan en la pantalla el personaje y su sombra
      def anil_web_size(width, height) = [[width, @ow_shadow_bitmap.width].max, [height, @ow_shadow_bitmap.height].max]

      def anil_web_follow
        @sprite.x = @rsprite.x
        @sprite.y = @rsprite.y
        @sprite.z = @event.screen_z(@ow_shadow_bitmap.height) - 1
      end
    end

    # 5) Game_Event#update: un evento quieto (ni se mueve, ni salta, ni espera, sin ruta obligada ni proceso paralelo) solo
    #    suma tiempo, anima su dibujo y mira si el jugador lo pisa. Acá se hace eso mismo de corrido, con la hora pedida una
    #    sola vez para todos.
    #    T: lo que vale para todos los eventos mientras Game_Map#update los recorre. Después de cada evento que pasa por el
    #    original, que puede cambiar cualquier cosa (o dejar pasar cuadros enteros), se vuelve a mirar. En un cuadro de más
    #    de 0,1 s (al entrar a un mapa) la hora avanza adentro del cuadro (sección 8): ahí, todos por el original.
    T = [false]
    ON, NOW, LAST, DELTA, PX, PY, STAIRS = *0..6
    # Lo que dice el nombre de un evento: 1 Lens of truth · 2 cambia el clima · 4 es una escalera lateral
    NAMES = Hash.new do |h, n|
      h[n] = (n.include?("#EOT") ? 1 : 0) | (n.match?(/(\w+)\((\d+),(\d+),(\w+)\)/) ? 2 : 0) | (n == "Slope" ? 4 : 0)
    end
    WEATHER = []
    SLOPES = []
    class << self
      def look(t)
        now = System.uptime
        return t[ON] = false if AnilWeb.long_frame?
        t[LAST] = nil
        t[PX] = $game_player.x
        t[PY] = $game_player.y
        t[STAIRS] = stairs
        t[NOW] = now
      end

      # Casillas con una escalera lateral (nil si el mapa no tiene). No se mueven: se arma una vez por mapa.
      def stairs
        list = $game_map.side_stairs[$game_map.map_id]
        if list.nil? || list.empty?
          SLOPES.clear
          return
        end
        unless list.equal?(SLOPES[0]) && list.size == SLOPES[1]
          SLOPES.replace([list, list.size, list.to_h { |e| [(e.x << 16) + e.y, true] }])
        end
        SLOPES[2]
      end

      # ¿Algún evento del mapa cambia el clima con su nombre?
      def weather?
        events = $game_map.events
        unless events.equal?(WEATHER[0]) && events.size == WEATHER[1]
          WEATHER.replace([events, events.size, events.each_value.any? { |e| NAMES[e.name] & 2 != 0 }])
        end
        WEATHER[2]
      end
    end

    module Tour   # Game_Map#update
      def anil_web_fast_update
        T[ON] = !$game_temp.in_menu
        T[NOW] = nil
        # (la capa de afuera, Auto Weather, compara todos los nombres en cada cuadro: si ninguno sirve, se saltea)
        EvFast.weather? ? anil_web_lab_update : weather_update
      ensure
        T[ON] = false
      end
    end

    module Rest   # Game_Event#update
      def anil_web_fast_update
        t = T
        if t[ON] && @updated_last_frame && @move_timer.nil? && @jump_timer.nil? && @interpreter.nil? && @wait_count == 0 &&
           !@need_refresh && !@move_route_forcing &&
           (@move_type == 0 || @stop_count < @command_delay || @starting || @locked) &&
           (name = NAMES[@event.name]) & 1 == 0 && EV_PLAIN_EVENT[self.class] && (now = t[NOW] || EvFast.look(t))
          last = @last_update_time
          unless last && last.equal?(t[LAST])
            t[LAST] = last
            t[DELTA] = last.nil? || last > now ? now - now : now - last
          end
          delta = t[DELTA]
          @to_update = true
          @moveto_happened = false
          @delta_t = delta
          @last_update_time = now
          if delta <= 0.25
            @moved_last_frame = @moved_this_frame
            @stopped_last_frame = @stopped_this_frame
            @moved_this_frame = false
            @stopped_this_frame = false
            @anime_count += delta if @step_anime
            @stop_count += delta if !@starting && !@locked
            if @lock_pattern
              # (sin animación)
            elsif @moved_last_frame && !@step_anime
              @pattern = @original_pattern
              @anime_count = 0
            elsif @anime_count > 0 && @anime_count >= (time = @move_speed >= 5 ? @move_time : @move_time / 2)
              @pattern = (@pattern + 1) % 4
              @anime_count -= time
            end
          end
          if (t[STAIRS] && name & 4 == 0 &&
              t[STAIRS][((@real_x / Game_Map::REAL_RES_X).round << 16) + (@real_y / Game_Map::REAL_RES_Y).round]) ||
             (@trigger == 2 ? t[PX] >= @x && t[PX] < @x + @width && t[PY] > @y - @height && t[PY] <= @y : @trigger == 3)
            check_event_trigger_auto
            t[NOW] = nil
          end
          return
        end
        on = t[ON]
        t[ON] = false
        anil_web_lab_update
        t[ON] = on && !$game_temp.in_menu
        t[NOW] = nil
      end
    end

    # 6) Sprite_Character#update (todas las capas): si desde la última vez que pasó entero por el original no cambió nada de
    #    lo que mira (el personaje, la cámara, el tono del día), volvería a ponerle a cada propiedad el valor que ya tiene.
    #    Si solo se movió la cámara, cambia su lugar en la pantalla (y nada, si estaba afuera y sigue afuera).
    #    Solo para eventos sin animaciones (el que tuvo alguna sigue en el original: su lista no se vacía), reflejo ni
    #    sombras dirigidas, con un dibujo de una sola imagen.
    #    V: número que sube cuando cambia algo que vale para todos los dibujos (TONE: el tono del día y la escena), y si
    #    falta vaciar la lista de animaciones que empezaron en este cuadro (la vacía el siguiente personaje, como siempre).
    V = [0, true]
    TONE = []
    PROBE = Struct.new(:tone).new

    module View   # Spriteset_Map#update
      def anil_web_fast_update
        tone = PROBE.tone
        pbDayNightTint(PROBE)   # (la del juego: acá queda el tono que le pondría a cada personaje)
        scene = $scene.class
        unless TONE[0] == tone.red && TONE[1] == tone.green && TONE[2] == tone.blue && TONE[3] == tone.gray &&
               TONE[4].equal?(scene)
          TONE.replace([tone.red, tone.green, tone.blue, tone.gray, scene])
          V[0] += 1
        end
        V[1] = true
        anil_web_lab_update
      end
    end

    module Look   # Game_Event
      MARGIN = 96   # píxeles alrededor de la pantalla (sombra, temblor…)

      # Lo que mira su dibujo: 0 versión · 1 a 21 el personaje · 22 y 23 la cámara · 24 ¿quedó afuera de la pantalla? ·
      # 25 ¿se ve su sombra? · 26 a 29 dónde queda afuera (nada si no se ve: size nil). Nada si no está quieto.
      def anil_web_look(size, shadow)
        return unless @move_timer.nil? && @jump_timer.nil? && @stair_begin_offset.nil? && @animation_id == 0
        map = @map || $game_map
        seen = [V[0], @to_update, @real_x, @real_y, @x, @y, @pattern, @direction, @character_name, @tile_id, @character_hue,
                @bush_depth, @transparent, @opacity, @blend_type, @shows_shadow, @x_offset, @y_offset, @bob_height, @width,
                @height, @always_on_top, map.display_x, map.display_y, false, shadow]
        return seen unless size && @to_update
        width, height = size
        middle = (@width * 16) + (@x_offset || 0)
        bottom = 32 + (@y_offset || 0)
        seen.push(-4 * (middle + (width / 2) + MARGIN), 4 * (Graphics.width + MARGIN + (width / 2) - middle),
                  -4 * (bottom + MARGIN), 4 * (Graphics.height + MARGIN + height - bottom))
      end

      # Qué cambió desde entonces: :nothing · :camera (hay que moverlo) · :shadow (solo a su sombra) · nil (otra cosa)
      def anil_web_change(seen)
        return unless @real_x == seen[2] && @real_y == seen[3] && @move_timer.nil? && @jump_timer.nil? &&
                      @stair_begin_offset.nil? && @animation_id == 0 && @to_update == seen[1] && @x == seen[4] &&
                      @y == seen[5] && @pattern == seen[6] && @direction == seen[7] && @character_name == seen[8] &&
                      @tile_id == seen[9] && @character_hue == seen[10] && @bush_depth == seen[11] &&
                      @transparent == seen[12] && @opacity == seen[13] && @blend_type == seen[14] &&
                      @shows_shadow == seen[15] && @x_offset == seen[16] && @y_offset == seen[17] &&
                      @bob_height == seen[18] && @width == seen[19] && @height == seen[20] && @always_on_top == seen[21]
        map = @map || $game_map
        x = map.display_x
        y = map.display_y
        return :nothing if x == seen[22] && y == seen[23]
        seen[22] = x
        seen[23] = y
        return seen[25] ? :shadow : :nothing unless seen[26]
        was_out = seen[24]
        x = @real_x - x
        y = @real_y - y
        out = seen[24] = x < seen[26] || x > seen[27] || y < seen[28] || y > seen[29]
        was_out && out ? :nothing : :camera
      end
    end

    module Still   # Sprite_Character#update
      def anil_web_fast_update
        ch = @character
        if ch && (seen = @anil_web_seen)
          if seen[0] == V[0] && @animations.empty? && @loopAnimations.empty? && @ombrelist.empty? && @reflection.nil? &&
             (what = ch.anil_web_change(seen))
            if V[1] && seen[1]
              V[1] = false
              SpriteAnimation.clear
            end
            return if what == :nothing
            if what == :camera
              self.x = ch.screen_x
              self.y = ch.screen_y
              self.z = ch.screen_z(@ch)
            end
            @ow_shadow.anil_web_follow if seen[25]
            return
          end
          @anil_web_seen = nil
        end
        anil_web_lab_update
        V[1] = true
        return unless EV_PLAIN_EVENT[ch.class] && instance_of?(::Sprite_Character) && $scene.is_a?(::Scene_Map) &&
                      @ow_shadow && @steps && @steps.empty? && @animations.empty? && @loopAnimations.empty? &&
                      @ombrelist.empty? && @reflection.nil? && @surfbase.nil? && @rockclimbbase.nil? &&
                      (!@charbitmapAnimated || @charbitmap.nil? || @charbitmap.length == 1) && @ow_shadow.anil_web_still?
        @anil_web_seen = ch.anil_web_look(@charbitmap && self.visible ? @ow_shadow.anil_web_size(@cw, @ch) : nil,
                                          @ow_shadow.anil_web_visible?)
      end
    end

    # 7) Game_Character#shows_shadow?(true), ¿lleva sombra?: el original busca en el nombre de su dibujo y en el suyo cada
    #    palabra de dos listas, armando 25 expresiones regulares por vez. El Pokémon que te sigue lo pregunta en cada cuadro, y
    #    cualquiera que camina, en cada paso. Con los mismos nombres da lo mismo: se recuerda. El terreno se mira siempre.
    module Listed
      LISTED = Hash.new { |h, graphic| h[graphic] = {} }
      def anil_web_fast_shows_shadow?(recalc = false)
        return @shows_shadow unless recalc
        graphic = character_name
        return false if nil_or_empty?(graphic) || transparent
        own = respond_to?(:name) ? name : false
        return anil_web_lab_shows_shadow?(recalc) if own.nil?
        listed = LISTED[graphic][own]
        if listed.nil?
          fold = OWShadowSettings::CASE_SENSITIVE_BLACKLISTS ? 0 : Regexp::IGNORECASE
          listed = OWShadowSettings::SHADOWLESS_CHARACTER_NAME.any? { |e| graphic[Regexp.new(e, fold)] } ||
                   (own && OWShadowSettings::SHADOWLESS_EVENT_NAME.any? { |e| own[/#{e}/] }) || false
          LISTED[graphic][own] = listed
        end
        return false if listed
        terrain = $game_map.terrain_tag(x, y)
        !(terrain && OWShadowSettings::SHADOWLESS_TERRAIN_NAME.any? { |e| terrain == e })
      end
    end
  end

  def self.lab_ev
    return if !EV_ON || @adjusted[:lab_ev]
    return unless defined?(::Sprite_Character) && defined?(::Game_Event)
    @adjusted[:lab_ev] = true
    EvFast::Hidden::RPG_UPDATE[0] = ::RPG::Sprite.instance_method(:update)
    EvFast::PROBE.tone = ::Tone.new(0, 0, 0, 0)
    sizes = [::Game_Map::TILE_WIDTH, ::Game_Map::TILE_HEIGHT, ::Game_Map::X_SUBPIXELS, ::Game_Map::Y_SUBPIXELS,
             ::TilemapRenderer::ZOOM_X, ::TilemapRenderer::ZOOM_Y]
    # (primero se miran todas las huellas: con un atajo puesto, el método ya es otro)
    prints = Hash.new do |h, name|
      c, m = name.split("#")
      k = (Object.const_get(c) rescue nil)
      h[name] = k.is_a?(Class) && (k.method_defined?(m) || k.private_method_defined?(m)) ? code_print(k, m.to_sym) : "no está"
    end
    bad = EV_PARTS.transform_values do |_, deps|
      deps.reject { |d| Array(EV_PRINTS[d]).include?(prints[d]) }.map { |d| "#{d} distinto: #{prints[d]}" }
    end
    %i[quietos dibujos].each { |part| bad[part] << "otros tamaños: #{sizes.inspect}" } unless sizes == [32, 32, 4, 4, 1, 1]
    EV_PARTS.each do |part, (hooks, _)|
      next unless bad[part].empty?
      hooks.each do |name, mod|
        c, m = name.split("#")
        k = Object.const_get(c)
        k.include(EvFast.const_get(mod))
        next unless m
        k.alias_method(:"anil_web_lab_#{m}", m)
        k.alias_method(m, :"anil_web_fast_#{m}")
      end
    end
    done = bad.select { |_, why| why.empty? }.keys
    skip = bad.reject { |_, why| why.empty? }.map { |part, why| "#{part} (#{why.join(', ')})" }
    log("laboratorio eventos=1: atajos con el mismo resultado #{done.empty? ? 'ninguno' : done.join(', ')}" \
        "#{skip.empty? ? '' : " · quedan como estaban: #{skip.join(', ')}"}")
  end

  # Salvajes visibles (Visible Overworld Wild Encounters): después de recibir el inicial, en cada cuadro se sortea
  # una casilla cerca del jugador y pbTileIsPossible dice si ahí puede aparecer un Pokémon. El original recorre dos
  # veces todos los eventos del mapa y recién al final mira si en esa casilla hay hierba, agua o cueva; casi nunca
  # la hay. Acá esa última pregunta va primero (no cambia nada ni usa el azar) y, si la casilla no sirve, ya está: la
  # respuesta es «no» igual. Si sirve, decide el original. Solo con el código de Añil (huella).
  SPAWN_PRINTS = {
    "Object#pbTileIsPossible" => %w[9babb64b],
    "PokemonEncounters#encounter_possible_here_on_tile?" => %w[d22c397b]
  }.freeze
  def self.lab_spawn
    return if !EV_ON || @adjusted[:lab_spawn]
    return unless Object.private_method_defined?(:pbTileIsPossible) && defined?(::PokemonEncounters)
    @adjusted[:lab_spawn] = true
    bad = SPAWN_PRINTS.filter_map do |d, ok|
      c, m = d.split("#")
      pr = code_print(Object.const_get(c), m.to_sym)
      ok.include?(pr) ? nil : "#{d} distinto: #{pr}"
    end
    unless bad.empty?
      log("laboratorio eventos=1: los salvajes visibles quedan como estaban (#{bad.join(', ')})")
      return
    end
    wrap(Object, :pbTileIsPossible, "lab") do |orig, args, blk|
      x, y = args
      next false if $game_map.valid?(x, y) && !$PokemonEncounters.encounter_possible_here_on_tile?(x, y)
      __send__(orig, *args, &blk)
    end
    log("laboratorio eventos=1: salvajes visibles: primero se mira el terreno y después los eventos (misma respuesta)")
  end

  # --- g) aleatorio: movimientos al azar del randomizer ---
  # Con el randomizer («Random Pokemon & Moves + Randomizer EX») cada especie nueva sortea sus movimientos con
  # find_valid_move → random_move, y cada random_move arma desde cero la lista de candidatos: los ~900
  # movimientos del juego, sacando los de KO en un golpe (ohko? crea un texto en minúsculas por movimiento y por
  # cada marca) y filtrando por potencia y tipo; después elige uno con sample. Son miles de objetos por sorteo
  # y ~20 sorteos por especie: en el iPhone, 1-2 s y varias limpiezas de memoria cada vez que aparece un salvaje
  # de una especie nueva. Acá la lista (la misma, en el mismo orden: los mismos objetos GameData::Move) se arma
  # la primera vez para cada combinación de «sin KO en un golpe», potencia mínima y tipos, y se guarda; el
  # sorteo es el mismo sample sobre una lista igual, así que con la misma semilla sale el mismo movimiento y el
  # azar del juego avanza igual. La lista solo depende de los datos de los movimientos (que no cambian) y de la
  # opción «sin KO en un golpe», que se consulta en cada sorteo. Solo si random_move, ohko? y
  # display_max_power son exactamente los de Añil (huella); si no, queda el original.
  RAND_ON = AnilWebLab.opt(:aleatorio, "0") != "0"
  RAND_PRINTS = {
    "Object#random_move" => %w[1500087e], "GameData::Move#ohko?" => %w[f647fba2],
    "GameData::Move#display_max_power" => %w[1cf9522a]
  }.freeze
  RAND_MAX_LISTS = 512
  @rand_st = Hash.new(0)
  @rand_lists = {}
  @rand_data = nil
  @rand_size = -1

  # La lista que armaría random_move(min_damage, types), o nil si los argumentos no son los de siempre (entonces
  # se usa el original). Misma cuenta que el original, una sola vez por combinación.
  def self.rand_move_list(min_damage, types)
    return nil unless min_damage.is_a?(Integer) && types.is_a?(Array)
    data = ::GameData::Move::DATA
    unless @rand_data.equal?(data) && @rand_size == data.size
      @rand_data = data
      @rand_size = data.size
      @rand_lists = {}
    end
    banned = ::RandomizedChallenge.ohko_banned?
    key = [banned, min_damage, types]
    list = @rand_lists[key]
    return list if list
    return nil if @rand_lists.size >= RAND_MAX_LISTS
    t = wall
    if min_damage == 0 && types.empty?
      moves = ::GameData::Move.keys
      if banned
        moves.reject! { |m| ::GameData::Move.get(m)&.ohko? }
      end
      list = moves.filter_map do |move_key|
        move_data = ::GameData::Move.get(move_key)
        next unless move_data
        move_data
      end
    else
      # Cada movimiento se queda o se va por sí solo (sin KO en un golpe, potencia, tipo), así que filtrar la
      # lista base (la de potencia 0 y cualquier tipo) da la misma lista en el mismo orden, sin volver a sacar
      # los de KO en un golpe
      base = rand_move_list(0, [])
      return nil unless base
      t = wall
      list = base.select do |move_data|
        !(min_damage.positive? && move_data.display_max_power < min_damage) &&
          (types.empty? || types.include?(move_data.type))
      end
    end
    list.freeze
    @rand_lists[[banned, min_damage, types.dup.freeze].freeze] = list
    @rand_st[:built] += 1
    @rand_st[:t_built] += wall - t
    list
  end

  def self.rand_note(kind, t0)
    @rand_st[kind] += 1
    @rand_st[:"t_#{kind}"] += wall - t0
  end

  def self.rand_flush
    st = @rand_st
    return if (st[:n] + st[:no]).zero?
    if RAND_ON
      log(format("laboratorio aleatorio=1: movimientos al azar %d (%.2f ms c/u) · listas armadas %d (%.1f ms c/u)%s",
                 st[:n], st[:n] > 0 ? (st[:t_n] - st[:t_built]) * 1000 / st[:n] : 0, st[:built],
                 st[:built] > 0 ? st[:t_built] * 1000 / st[:built] : 0,
                 st[:no] > 0 ? format(" · originales %d (%.2f ms c/u)", st[:no], st[:t_no] * 1000 / st[:no]) : ""))
    else
      log(format("laboratorio aleatorio=0: movimientos al azar originales %d (%.2f ms c/u)",
                 st[:no], st[:t_no] * 1000 / st[:no]))
    end
    @rand_st = Hash.new(0)
  end

  module RandFast
    def anil_web_fast_random_move(min_damage = 0, types = [], for_tm = false)
      t = AnilWeb.wall
      list = AnilWeb.rand_move_list(min_damage, types)
      if list.nil?
        r = anil_web_lab_random_move(min_damage, types, for_tm)
        AnilWeb.rand_note(:no, t)
        return r
      end
      r = list.empty? ? nil : list.sample
      AnilWeb.rand_note(:n, t)
      r
    end

    def anil_web_timed_random_move(*args)
      t = AnilWeb.wall
      r = anil_web_lab_random_move(*args)
      AnilWeb.rand_note(:no, t)
      r
    end
  end

  def self.lab_rand
    return if @adjusted[:lab_rand]
    return unless Object.private_method_defined?(:random_move) && defined?(::RandomizedChallenge) &&
                  defined?(::GameData::Move::DATA)
    @adjusted[:lab_rand] = true
    ::Object.send(:include, RandFast)
    ::Object.send(:alias_method, :anil_web_lab_random_move, :random_move)
    use = :anil_web_timed_random_move
    msg = "laboratorio aleatorio=0: se mide random_move (el original)"
    if RAND_ON
      bad = RAND_PRINTS.filter_map do |d, ok|
        c, m = d.split("#")
        k = (Object.const_get(c) rescue nil)
        next "#{d} no está" unless k.is_a?(Module) && (k.method_defined?(m) || k.private_method_defined?(m))
        pr = code_print(k, m.to_sym)
        ok.include?(pr) ? nil : "#{d} distinto: #{pr}"
      end
      if bad.empty?
        use = :anil_web_fast_random_move
        msg = "laboratorio aleatorio=1: movimientos al azar del randomizer con la lista guardada (mismo sorteo)"
      else
        msg = "laboratorio aleatorio=1: queda el original (#{bad.join(', ')})"
      end
    end
    ::Object.send(:alias_method, :random_move, use)
    ::Object.send(:private, :random_move, :anil_web_lab_random_move, :anil_web_fast_random_move,
                  :anil_web_timed_random_move)
    log(msg)
  end

  # --- h) pokedex: página de datos de la Pokédex ([MUI] Pokedex Data Page) ---
  # Al pasar de especie en la página de datos, pbGenerateDataLists recorre todas las especies del juego (con sus
  # formas) y para cada una pregunta display_species? hasta tres veces; la primera pregunta de display_species?
  # es `dexlist.any? { |dex| dex[:species] == @species }`, que recorre la lista de la Pokédex (~1000) desde el
  # principio en cada pregunta: millones de vueltas (en el iPhone, 2-3,6 s por especie). Después pbSortDataList
  # busca cada especie de cada lista otra vez desde el principio de la Pokédex. Acá, solo mientras corre
  # pbGenerateDataLists o pbFilterDataList (que no cambian la lista), las especies de la lista se anotan una
  # vez: si la especie no está, display_species? da false como el original; si está, se llama al original con
  # una lista cuyo any? da true (lo que daría el original), y sigue igual con el resto de las preguntas.
  # pbSortDataList hace lo mismo con la posición de cada especie (la primera, como el original). Solo si las
  # entradas son las de siempre (Hash con :species de tipo Symbol y sin valores calculados) y con la huella de
  # Añil de los tres métodos; si no, queda el original.
  DEX_ON = AnilWebLab.opt(:pokedex, "0") != "0"
  DEX_PRINTS = {
    "GameData::Species#display_species?" => %w[e703f616],
    "PokemonPokedexInfo_Scene#pbGenerateDataLists" => %w[667aec31],
    "PokemonPokedexInfo_Scene#pbFilterDataList" => %w[dc502754],
    "PokemonPokedexInfo_Scene#pbSortDataList" => %w[2c44c5d2]
  }.freeze
  @dex_scope = nil   # [lista, especies (Hash) o false] mientras corre pbGenerateDataLists / pbFilterDataList
  @dex_st = Hash.new(0)

  # Lista cuyo any? da true sin recorrer nada (la especie ya se sabe que está)
  DEX_FOUND = Object.new
  def DEX_FOUND.any?(*)
    true
  end
  DEX_FOUND.freeze

  # Las especies de la lista (Hash especie => true), o nil si no se puede asegurar el mismo resultado
  def self.dex_species_of(list)
    h = {}
    list.each do |dex|
      return nil unless dex.instance_of?(::Hash) && dex.default_proc.nil? && dex.default.nil?
      s = dex[:species]
      return nil unless s.is_a?(::Symbol)
      h[s] = true
    end
    h
  end

  def self.dex_members(list)
    sc = @dex_scope
    return nil unless sc && sc[0].equal?(list)
    sc[1] = (dex_species_of(list) || false) if sc[1].nil?
    sc[1] || nil
  end

  def self.dex_scoped(list)
    prev = @dex_scope
    @dex_scope = list.is_a?(::Array) ? [list, nil] : nil
    t = wall
    yield
  ensure
    @dex_scope = prev
    @dex_st[:n] += 1
    @dex_st[:t] += wall - t if t
  end


  def self.dex_flush
    return if @dex_st[:n].zero?
    log(format("laboratorio pokedex=1: listas de la página de datos %d (%.0f ms c/u)", @dex_st[:n],
               @dex_st[:t] * 1000 / @dex_st[:n]))
    @dex_st = Hash.new(0)
  end

  module DexFast
    module Species
      def anil_web_fast_display_species?(dexlist, species, special = false, skip_owned_check = false)
        set = AnilWeb.dex_members(dexlist)
        return anil_web_lab_display_species?(dexlist, species, special, skip_owned_check) if set.nil?
        return false unless set.include?(@species)
        anil_web_lab_display_species?(AnilWeb::DEX_FOUND, species, special, skip_owned_check)
      end
    end

    module Scene
      def anil_web_fast_pbGenerateDataLists(*args)
        AnilWeb.dex_scoped(@dexlist) { anil_web_lab_pbGenerateDataLists(*args) }
      end

      def anil_web_fast_pbFilterDataList(*args)
        AnilWeb.dex_scoped(@dexlist) { anil_web_lab_pbFilterDataList(*args) }
      end

      # Misma lista que el original: cada id va a la posición de la primera entrada de su especie
      def anil_web_fast_pbSortDataList(list, sortlist = nil)
        sortlist = @dexlist if sortlist.nil?
        return anil_web_lab_pbSortDataList(list, sortlist) unless list.is_a?(::Array) && sortlist.is_a?(::Array)
        pos = {}
        sortlist.each_with_index do |dex, i|
          s = dex.is_a?(::Hash) ? dex[:species] : dex
          return anil_web_lab_pbSortDataList(list, sortlist) unless s.is_a?(::Symbol) &&
                                                                   (!dex.is_a?(::Hash) || (dex.default_proc.nil? && dex.default.nil?))
          pos[s] = i unless pos.key?(s)
        end
        newSort = []
        list.each do |id|
          sp = ::GameData::Species.get(id).species
          i = pos[sp]
          next if i.nil?
          newSort[i] = [] if !newSort[i]
          newSort[i].push(id)
        end
        newSort.compact!
        newSort.flatten!
        newSort.uniq!
        newSort
      end
    end
  end

  def self.lab_dex
    return if !DEX_ON || @adjusted[:lab_dex]
    return unless defined?(::PokemonPokedexInfo_Scene) && ::PokemonPokedexInfo_Scene.method_defined?(:pbGenerateDataLists) &&
                  ::GameData::Species.method_defined?(:display_species?)
    @adjusted[:lab_dex] = true
    bad = DEX_PRINTS.filter_map do |d, ok|
      c, m = d.split("#")
      k = (Object.const_get(c) rescue nil)
      next "#{d} no está" unless k.is_a?(Module) && (k.method_defined?(m) || k.private_method_defined?(m))
      pr = code_print(k, m.to_sym)
      ok.include?(pr) ? nil : "#{d} distinto: #{pr}"
    end
    unless bad.empty?
      log("laboratorio pokedex=1: queda el original (#{bad.join(', ')})")
      return
    end
    ::GameData::Species.send(:include, DexFast::Species)
    ::PokemonPokedexInfo_Scene.send(:include, DexFast::Scene)
    [[::GameData::Species, :display_species?], [::PokemonPokedexInfo_Scene, :pbGenerateDataLists],
     [::PokemonPokedexInfo_Scene, :pbFilterDataList], [::PokemonPokedexInfo_Scene, :pbSortDataList]].each do |k, m|
      k.send(:alias_method, :"anil_web_lab_#{m}", m)
      k.send(:alias_method, m, :"anil_web_fast_#{m}")
    end
    log("laboratorio pokedex=1: página de datos de la Pokédex sin recorrer la Pokédex entera por cada especie (mismas listas)")
  end

  # --- i) especies: randomizer con todas las especies desde el principio (CAMBIA EL JUEGO: pedido del usuario) ---
  # No es una optimización. Con la regla «Randomizar progresivo» encendida (la de por defecto del Modo Random),
  # el randomizer solo deja salir especies con estadísticas base totales dentro de un rango según las medallas
  # (0-1 medalla: hasta 400; 2: 440; 3: 480 y desde 350; … 6: 600; 7 o más: 800): así no salen legendarios ni
  # pseudolegendarios hasta el final. Con especies=1, para elegir la especie no se mira ese rango (como con la
  # regla apagada), pero los movimientos siguen la regla como siempre, y respeta las generaciones elegidas (gen
  # 1 y 2, o todas) y la lista negra del juego. El nivel no cambia: es el de cada ruta, entrenador o regalo.
  # Con encuentros fijos por ruta, la especie de cada lugar se elige entre todas (no entre las de estadísticas
  # parecidas). No cambia el formato de la partida.
  SPECIES_ON = AnilWebLab.opt(:especies, "0") != "0"
  @species_n = 0

  module SpeciesAll
    def anil_web_all_valid_bst?(*_args)
      AnilWeb.species_note
      true
    end

    def anil_web_all_find_similar_bst_species(*_args)
      AnilWeb.species_note
      valid_random_species
    end
  end

  def self.species_note
    @species_n += 1
  end

  def self.species_flush
    return if @species_n.zero?
    log("laboratorio especies=1: especies al azar revisadas sin el rango de estadísticas por medallas #{@species_n}")
    @species_n = 0
  end

  def self.lab_species
    return if !SPECIES_ON || @adjusted[:lab_species]
    return unless defined?(::RandomizedChallenge) && Object.private_method_defined?(:valid_bst?)
    @adjusted[:lab_species] = true
    ::Object.send(:include, SpeciesAll)
    ::Object.send(:alias_method, :anil_web_lab_valid_bst?, :valid_bst?)
    ::Object.send(:alias_method, :valid_bst?, :anil_web_all_valid_bst?)
    ::Object.send(:private, :valid_bst?, :anil_web_lab_valid_bst?, :anil_web_all_valid_bst?,
                  :anil_web_all_find_similar_bst_species)
    enc = defined?(::PokemonEncounters) && ::PokemonEncounters.private_method_defined?(:find_similar_bst_species)
    if enc
      ::PokemonEncounters.send(:alias_method, :anil_web_lab_find_similar_bst_species, :find_similar_bst_species)
      ::PokemonEncounters.send(:alias_method, :find_similar_bst_species, :anil_web_all_find_similar_bst_species)
      ::PokemonEncounters.send(:private, :find_similar_bst_species)
    end
    log("laboratorio especies=1: randomizer con todas las especies desde el principio (legendarios y " \
        "pseudolegendarios incluidos; mismas generaciones, mismos niveles; cambia el juego)")
  end

  # --- j) rutas: recordar qué imágenes y sonidos del juego existen ---
  # pbResolveBitmap, RTP.exists? y RTP.getPath le preguntan al disco por cada imagen o sonido (abren el archivo y
  # leen un byte, o lo buscan con 2 a 6 extensiones): unos 5 ms por imagen en la compu y más en el iPhone. La
  # mochila lo hace 15 veces por cada movimiento del cursor (íconos, «Nv.», objeto), el equipo unas 200 al
  # abrirse (las Poké Balls de cada panel) y cada sonido 4 a 6 veces. Los archivos del juego no cambian mientras
  # se juega: con rutas=1 la respuesta para cada nombre relativo bajo Graphics/ o Audio/ se recuerda (es la que
  # dio el disco la primera vez). Si el juego escribe, borra o renombra cualquier archivo, crea o borra una
  # carpeta, guarda una imagen o monta otra carpeta, se olvida todo y se vuelve a preguntar al disco.
  PATHS_ON = AnilWebLab.opt(:rutas, "0") != "0"
  PATHS_PRINTS = {
    "Object#pbResolveBitmap" => %w[86b26470],
    "Object#pbTryString" => %w[5d2e9765],
    "Object#pbGetFileChar" => %w[2df34984],
    "Object#canonicalize" => %w[2a9a87d3],
    "RTP.exists?" => %w[b2ee6bde],
    "RTP.getPath" => %w[dd4c9d13],
    "RTP.eachPathFor" => %w[9dff5e34],
    "RTP.eachPath" => %w[79993601]
  }.freeze
  PATHS_KEY = %r{\A(?:\./)?(?:Graphics|Audio)/}i
  PATHS_WRITE = File::WRONLY | File::RDWR | File::CREAT | File::TRUNC | File::APPEND
  @paths_bmp = {}   # nombre => ruta (congelada) o nil
  @paths_ex = {}    # nombre + extensiones => true / false
  @paths_get = {}   # nombre + extensiones => ruta (congelada) o :self (el mismo nombre que se pasó)
  @paths_st = Hash.new(0)

  class << self
    attr_reader :paths_bmp, :paths_ex, :paths_get
  end

  def self.paths_forget
    return if @paths_bmp.empty? && @paths_ex.empty? && @paths_get.empty?
    @paths_bmp.clear
    @paths_ex.clear
    @paths_get.clear
    @paths_st[:forgot] += 1
  end

  def self.paths_hit
    @paths_st[:hit] += 1
  end

  def self.paths_miss(dt)
    @paths_st[:miss] += 1
    @paths_st[:t] += dt
  end

  # Clave para RTP.exists? / RTP.getPath, o nil si no se recuerda (nombres raros, absolutos o fuera del juego)
  def self.paths_key(filename, extensions)
    return nil unless filename.instance_of?(::String) && PATHS_KEY.match?(filename) &&
                      extensions.instance_of?(::Array) && extensions.all? { |e| e.instance_of?(::String) }
    extensions.empty? ? filename : ([filename] + extensions).join("\0")
  rescue StandardError
    nil
  end

  # ¿File.new / File.open solo para leer? (cualquier otra cosa hace olvidar lo recordado)
  def self.paths_read_only?(args, kw)
    m = args[1].is_a?(::Hash) ? nil : args[1]
    m = kw[:mode] if m.nil?
    fl = kw[:flags]
    return false if fl && !(fl.is_a?(::Integer) && (fl & PATHS_WRITE).zero?)
    case m
    when nil then true
    when ::String then !m.split(":", 2)[0].to_s.match?(/[wa+]/)
    when ::Integer then (m & PATHS_WRITE).zero?
    else false
    end
  rescue StandardError
    false
  end

  def self.paths_flush
    n = @paths_st[:hit] + @paths_st[:miss]
    return if n.zero?
    c = @paths_st[:miss].zero? ? 0 : @paths_st[:t] * 1000 / @paths_st[:miss]
    log(format("laboratorio rutas=1: imágenes y sonidos ya buscados %d (sin ir al disco) · buscados en el disco " \
               "%d (%.1f ms c/u) · ahorro estimado %.0f ms%s", @paths_st[:hit], @paths_st[:miss], c,
               @paths_st[:hit] * c, @paths_st[:forgot].zero? ? "" : " · olvidados #{@paths_st[:forgot]} vez/veces " \
               "(el juego escribió un archivo)"))
    @paths_st = Hash.new(0)
  end

  module PathsFast
    module Kern
      private

      def anil_web_fast_pbResolveBitmap(x)
        return anil_web_lab_pbResolveBitmap(x) unless x.instance_of?(::String) && AnilWeb::PATHS_KEY.match?(x)
        c = AnilWeb.paths_bmp
        if c.key?(x)
          AnilWeb.paths_hit
          v = c[x]
          return v && v.dup
        end
        t = AnilWeb.wall
        r = anil_web_lab_pbResolveBitmap(x)
        AnilWeb.paths_miss(AnilWeb.wall - t)
        c[x] = r.dup.freeze if r.nil? || r.instance_of?(::String)
        r
      end
    end

    module Rtp
      def anil_web_fast_exists?(filename, extensions = [])
        k = AnilWeb.paths_key(filename, extensions)
        return anil_web_lab_exists?(filename, extensions) if k.nil?
        c = AnilWeb.paths_ex
        if c.key?(k)
          AnilWeb.paths_hit
          return c[k]
        end
        t = AnilWeb.wall
        r = anil_web_lab_exists?(filename, extensions)
        AnilWeb.paths_miss(AnilWeb.wall - t)
        c[k] = r if r == true || r == false
        r
      end

      def anil_web_fast_getPath(filename, extensions = [])
        k = AnilWeb.paths_key(filename, extensions)
        return anil_web_lab_getPath(filename, extensions) if k.nil?
        c = AnilWeb.paths_get
        if c.key?(k)
          AnilWeb.paths_hit
          v = c[k]
          return v.equal?(:self) ? filename : v.dup
        end
        t = AnilWeb.wall
        r = anil_web_lab_getPath(filename, extensions)
        AnilWeb.paths_miss(AnilWeb.wall - t)
        if r.equal?(filename)
          c[k] = :self
        elsif r.instance_of?(::String)
          c[k] = r.dup.freeze
        end
        r
      end
    end

    # File.new, File.open y Kernel#open pasan por File#initialize
    module FileOpen
      def initialize(*args, **kw, &blk)
        AnilWeb.paths_forget unless AnilWeb.paths_read_only?(args, kw)
        super
      end
    end
  end

  # Antes de cualquier cosa que pueda crear, borrar o cambiar archivos o carpetas: olvidar lo recordado
  def self.paths_forget_before(target, meths)
    mod = Module.new
    meths.each do |m|
      next unless target.method_defined?(m) || target.private_method_defined?(m)
      priv = target.private_method_defined?(m)
      mod.send(:define_method, m) do |*a, &b|
        AnilWeb.paths_forget
        super(*a, &b)
      end
      mod.send(:ruby2_keywords, m)
      mod.send(:private, m) if priv
    end
    target.prepend(mod) unless mod.instance_methods(false).empty? && mod.private_instance_methods(false).empty?
  end

  def self.lab_paths
    return if !PATHS_ON || @adjusted[:lab_paths]
    return unless defined?(::RTP) && ::Object.private_method_defined?(:pbResolveBitmap)
    @adjusted[:lab_paths] = true
    bad = PATHS_PRINTS.filter_map do |d, ok|
      if d.include?("#")
        c, m = d.split("#")
        k = (Object.const_get(c) rescue nil)
      else
        c, m = d.split(".")
        k = (Object.const_get(c).singleton_class rescue nil)
      end
      next "#{d} no está" unless k.is_a?(Module) && (k.method_defined?(m) || k.private_method_defined?(m))
      pr = code_print(k, m.to_sym)
      ok.include?(pr) ? nil : "#{d} distinto: #{pr}"
    end
    unless bad.empty?
      log("laboratorio rutas=1: queda el original (#{bad.join(', ')})")
      return
    end
    # Primero lo que hace olvidar (para no recordar nunca algo que el juego cambió)
    ::File.prepend(PathsFast::FileOpen)
    paths_forget_before(::File.singleton_class, %i[delete unlink rename symlink link truncate mkfifo])
    paths_forget_before(::IO.singleton_class, %i[write binwrite sysopen copy_stream])
    paths_forget_before(::Dir.singleton_class, %i[mkdir rmdir unlink delete])
    paths_forget_before(::Bitmap, %i[to_file save_png save_to_png]) if defined?(::Bitmap)
    paths_forget_before(::System.singleton_class, %i[mount unmount reload_cache]) if defined?(::System)
    paths_forget_before(::Object, %i[pbDownloadToFile])
    ::Object.send(:include, PathsFast::Kern)
    ::Object.send(:alias_method, :anil_web_lab_pbResolveBitmap, :pbResolveBitmap)
    ::Object.send(:alias_method, :pbResolveBitmap, :anil_web_fast_pbResolveBitmap)
    ::Object.send(:private, :pbResolveBitmap, :anil_web_lab_pbResolveBitmap)
    sc = ::RTP.singleton_class
    sc.send(:include, PathsFast::Rtp)
    %i[exists? getPath].each do |m|
      sc.send(:alias_method, :"anil_web_lab_#{m}", m)
      sc.send(:alias_method, m, :"anil_web_fast_#{m}")
    end
    log("laboratorio rutas=1: se recuerda qué imágenes y sonidos del juego existen (mismas respuestas; se olvida " \
        "si el juego escribe o borra un archivo)")
  end

  # --- k) mochila: paneles del equipo en la mochila ---
  # En la mochila, cada movimiento del cursor vuelve a asignar los 6 Pokémon a sus paneles (pbRefreshParty): cada
  # panel recarga el ícono (una imagen nueva que se crea y se tira) y vuelve a escribir PS, nivel y género con
  # contorno (unas 160 escrituras de texto en total) aunque nada haya cambiado. Con mochila=1, si el panel ya
  # tiene ese mismo Pokémon y todo lo que se dibuja es igual que la última vez (PS, estado, nivel, género,
  # variocolor, Pokérus, anotación, ícono, fuente), se hace lo mismo menos recargar el ícono y redibujar el texto:
  # el resultado en pantalla es el mismo. Si algo cambió (o es un Pokémon oscuro o un ícono animado), el original.
  BAG_ON = AnilWebLab.opt(:mochila, "0") != "0"
  BAG_PRINTS = {
    "PokemonBagPartyPanel#pokemon=" => %w[59b01e41],
    "PokemonBagPartyPanel#refresh" => %w[1f1cd3bd],
    "PokemonIconSprite#pokemon=" => %w[f082b0c9],
    "PokemonIconSprite#update" => %w[74bf21d],
    "HeldItemIconSprite#pokemon=" => %w[766dbf62],
    "Sprite#set_plugin_icon_pattern" => %w[f707da1f],
    "Sprite#set_shadow_icon_pattern" => %w[3f38fec4],
    "Window_PokemonBag#refresh" => %w[5b30a8af],
    "Window_PokemonBag#drawItem" => %w[fdd670f3],
    "Window_PokemonBag#drawCursor" => %w[c8c82d6b],
    "Window_PokemonBag#itemCount" => %w[86d5fbe7],
    "Window_PokemonBag#itemRect" => %w[18e21d75]
  }.freeze
  @bag_st = Hash.new(0)

  # Lo que dibuja la lista de objetos (Window_PokemonBag#refresh): filas visibles, cursor, colores y tamaño
  def self.bag_list_sig(win, bag, pocket, filterlist, sorting, p1, p2, selarrow, adapter)
    c = win.contents
    return nil unless c && !c.disposed?
    n = win.itemCount
    top = win.top_item
    rows = []
    thispocket = bag.pockets[pocket]
    n.times do |i|
      next if i < top - 1 || i > top + win.page_item_max
      if i == n - 1
        rows << [:close, i]
        next
      end
      entry = filterlist ? thispocket[filterlist[pocket][i]] : thispocket[i]
      it = entry[0]
      d = ::GameData::Item.get(it)
      rows << [i, it, entry[1], bag.registered?(it), bag.favourite?(it), pbCanRegisterItem?(it),
               d.is_machine? ? [adapter.getDisplayNameMachineNumber(it), adapter.getDisplayNameMachineName(it)] :
                               adapter.getDisplayName(it)]
    end
    r = win.itemRect(win.index)
    bc = win.baseColor
    sc = win.shadowColor
    f = c.font
    [c.object_id, c.width, c.height, win.width - win.borderX, win.height - win.borderY, win.index, n, top,
     win.page_item_max, [r.x, r.y, r.width, r.height], pocket, sorting, p1, p2, !selarrow.nil?,
     bc && [bc.red, bc.green, bc.blue, bc.alpha], sc && [sc.red, sc.green, sc.blue, sc.alpha],
     f && [f.name, f.size, f.bold, f.italic], rows]
  rescue StandardError
    nil
  end

  def self.bag_overlay_sig(pk, text, text_color)
    [pk.egg?, text&.dup, text_color, pk.hp, pk.totalhp, pk.fainted?, pk.status, pk.pokerusStage, pk.male?,
     pk.female?, pk.shiny?, pk.level, (MessageConfig.pbGetSystemFontName rescue nil),
     (MessageConfig.pbGetSmallFontName rescue nil)]
  rescue StandardError
    nil
  end

  def self.bag_icon_sig(pk)
    shadow = pk.respond_to?(:shadowPokemon?) && pk.shadowPokemon?
    return nil if shadow
    hue = pk.respond_to?(:super_shiny?) && pk.super_shiny? ? pk.super_shiny_hue : 0
    [::GameData::Species.icon_filename_from_pokemon(pk), hue, pk.perma_faint]
  rescue StandardError
    nil
  end

  # ¿El ícono es una imagen quieta (no un GIF animado) y sin el dibujo de Pokémon oscuro?
  def self.bag_icon_still?(icon, value)
    return false unless icon && !icon.disposed? && icon.pokemon.equal?(value)
    return false if icon.respond_to?(:pattern) && !icon.pattern.nil?
    ab = icon.instance_variable_get(:@animBitmap)
    return false unless ab.is_a?(::AnimatedBitmap) && !ab.disposed?
    inner = ab.instance_variable_get(:@bitmap)
    return false unless inner.is_a?(::GifBitmap)
    bm = inner.bitmap
    !(bm.respond_to?(:animated?) && bm.animated?)
  rescue StandardError
    false
  end

  def self.bag_note(skip)
    @bag_st[skip ? :skip : :full] += 1
  end

  def self.bag_flush
    return if (@bag_st[:skip] + @bag_st[:full] + @bag_st[:lskip] + @bag_st[:lfull]).zero?
    log("laboratorio mochila=1: paneles del equipo sin volver a dibujar #{@bag_st[:skip]} · dibujados " \
        "#{@bag_st[:full]} · lista de objetos sin volver a dibujar #{@bag_st[:lskip]} · dibujada #{@bag_st[:lfull]}")
    @bag_st = Hash.new(0)
  end

  def self.bag_list_note(skip)
    @bag_st[skip ? :lskip : :lfull] += 1
  end

  module BagListFast
    def anil_web_fast_refresh
      @item_max = itemCount
      self.update_cursor_rect
      sig = AnilWeb.bag_list_sig(self, @bag, @pocket, @filterlist, @sorting, @party1sel, @party2sel, @selarrow,
                                 @adapter)
      if sig && sig == @anil_web_list_sig
        AnilWeb.bag_list_note(true)
        return
      end
      AnilWeb.bag_list_note(false)
      @anil_web_list_sig = nil
      r = anil_web_lab_refresh
      @anil_web_list_sig = AnilWeb.bag_list_sig(self, @bag, @pocket, @filterlist, @sorting, @party1sel, @party2sel,
                                                @selarrow, @adapter)
      r
    end
  end

  module BagFast
    def anil_web_fast_pokemon=(value)
      if value.equal?(@pokemon) && !@refreshBitmap && @anil_web_icon_sig && @anil_web_overlay_sig &&
         AnilWeb.bag_icon_still?(@pkmnsprite, value) && AnilWeb.bag_icon_sig(value) == @anil_web_icon_sig &&
         AnilWeb.bag_overlay_sig(value, @text, @text_color) == @anil_web_overlay_sig
        AnilWeb.bag_note(true)
        @helditemsprite.pokemon = value if @helditemsprite && !@helditemsprite.disposed?
        @pkmnsprite.update
        refresh
        return
      end
      AnilWeb.bag_note(false)
      @anil_web_icon_sig = nil
      send(:anil_web_lab_pokemon=, value)
      @anil_web_icon_sig = AnilWeb.bag_icon_sig(value)
    end

    # Anota qué quedó dibujado cada vez que el panel vuelve a escribir su texto (por cualquier camino)
    def anil_web_fast_refresh
      was = @refreshBitmap
      @anil_web_overlay_sig = nil if was
      r = anil_web_lab_refresh
      if was && !@refreshBitmap && @pokemon
        @anil_web_overlay_sig = AnilWeb.bag_overlay_sig(@pokemon, @text, @text_color)
      end
      r
    end
  end

  def self.lab_bag
    return if !BAG_ON || @adjusted[:lab_bag]
    return unless defined?(::PokemonBagPartyPanel) && defined?(::PokemonIconSprite) && defined?(::GifBitmap) &&
                  defined?(::Window_PokemonBag)
    @adjusted[:lab_bag] = true
    bad = BAG_PRINTS.filter_map do |d, ok|
      c, m = d.split("#")
      k = (Object.const_get(c) rescue nil)
      next "#{d} no está" unless k.is_a?(Module) && (k.method_defined?(m) || k.private_method_defined?(m))
      pr = code_print(k, m.to_sym)
      ok.include?(pr) ? nil : "#{d} distinto: #{pr}"
    end
    unless bad.empty?
      log("laboratorio mochila=1: queda el original (#{bad.join(', ')})")
      return
    end
    ::PokemonBagPartyPanel.send(:include, BagFast)
    %i[pokemon= refresh].each do |m|
      ::PokemonBagPartyPanel.send(:alias_method, :"anil_web_lab_#{m}", m)
      ::PokemonBagPartyPanel.send(:alias_method, m, :"anil_web_fast_#{m}")
    end
    ::Window_PokemonBag.send(:include, BagListFast)
    ::Window_PokemonBag.send(:alias_method, :anil_web_lab_refresh, :refresh)
    ::Window_PokemonBag.send(:alias_method, :refresh, :anil_web_fast_refresh)
    log("laboratorio mochila=1: los paneles del equipo y la lista de objetos de la mochila solo se vuelven a " \
        "dibujar si algo cambió (mismo dibujo)")
  end

  # --- c) pre ---
  def self.lab_pre
    return if @adjusted[:lab_pre] || AnilWebLab.opt(:pre, "0") != "1"
    # Si el juego tiene la pantalla congelada (entre Graphics.freeze y transition) no se dibuja nada y una
    # transición propia le arruinaría la suya: se deja para la próxima revisión (cuadros 30, 120, 600)
    fc = (Graphics.frame_count rescue nil)
    anil_web_frame
    if fc.nil? || Graphics.frame_count == fc
      log_once(:lab_pre_wait, "laboratorio pre=1: pantalla congelada; se precalienta más tarde")
      return
    end
    @adjusted[:lab_pre] = true
    t = wall
    done = []
    bmp = Bitmap.new(8, 8) # (recién creado: todos los píxeles transparentes)
    vp = Viewport.new(0, 0, 640, 480)
    vp.z = 99_999
    setups = [
      ->(sp) { sp.tone = Tone.new(10, -10, 10, 30) }, ->(sp) { sp.color = Color.new(255, 0, 0, 100) },
      ->(sp) { sp.blend_type = 1 }, ->(sp) { sp.blend_type = 2 }, ->(sp) { sp.opacity = 128 },
      ->(sp) { sp.bush_depth = 4 }, ->(sp) { sp.zoom_x = 2.0; sp.angle = 15 },
      ->(sp) { sp.wave_amp = 2 if sp.respond_to?(:wave_amp=) }
    ]
    sprites = setups.map do |f|
      sp = Sprite.new(vp)
      sp.bitmap = bmp
      f.call(sp)
      sp
    end
    vt = Viewport.new(0, 0, 1, 1) # (1 píxel, tono casi nulo, un cuadro)
    vt.z = 99_998
    vt.tone = Tone.new(-1, 1, 0, 1)
    st = Sprite.new(vt)
    st.bitmap = bmp
    anil_web_frame
    done << "sprites"
    vt.tone = Tone.new(0, 0, 0, 0)
    vt.color = Color.new(0, 0, 0, 1)
    anil_web_frame
    done << "viewport"
    (sprites + [st]).each(&:dispose)
    vt.dispose
    vp.dispose
    bmp.dispose
    if Graphics.respond_to?(:freeze) && Graphics.respond_to?(:transition)
      Graphics.freeze
      Graphics.transition(2)
      done << "transición"
    end
    log(format("laboratorio pre=1: efectos precalentados en %.0f ms (%s)", (wall - t) * 1000, done.join(", ")))
  rescue StandardError => e
    log("laboratorio pre=1: no se pudo precalentar (#{e.class}: #{e.message})")
  end

  # Un cuadro del motor sin pasar por los ganchos de Graphics.update (perfil, tirones, ajustes)
  def self.anil_web_frame
    Graphics.anil_web_update
  end

  log("laboratorio: interruptores " + (AnilWebLab::OPTS.empty? ? "(ninguno: todo como antes)" : AnilWebLab::OPTS.map { |k, v| "#{k}=#{v}" }.join(" · ")) +
      " · gc=#{@gc_mode} · caché de imágenes #{@img_on ? "#{IMG_MPX} Mpx" : 'no'}")
end
