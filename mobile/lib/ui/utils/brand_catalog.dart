/// Catálogo puro en Dart para identificación automática de marcas principales
/// (Multimedia, Social, Gaming, Navegadores, Desarrollo y Productividad)
/// a partir del nombre, ruta de ejecutable o dominio web.
library;

enum BrandId {
  // Multimedia & Streaming
  youtube,
  spotify,
  twitch,
  netflix,
  primeVideo,
  disneyPlus,
  soundcloud,
  vlc,
  // Comunicación & Social
  discord,
  whatsapp,
  telegram,
  xTwitter,
  instagram,
  reddit,
  // Gaming
  steam,
  epicGames,
  riotValorant,
  minecraft,
  xbox,
  battleNet,
  eaApp,
  obsStudio,
  // Navegadores & Dev/Productividad
  chrome,
  edge,
  firefox,
  opera,
  brave,
  vsCode,
  github,
  chatgpt,
  notion,
  visualStudio,
  terminal,
  // Fallback genérico
  genericWeb,
  genericApp,
}

class BrandMetadata {
  final BrandId id;
  final String label;
  final int primaryColorHex;
  final int foregroundColorHex;
  final String monogram;

  const BrandMetadata({
    required this.id,
    required this.label,
    required this.primaryColorHex,
    required this.foregroundColorHex,
    required this.monogram,
  });

  bool get isKnownBrand =>
      id != BrandId.genericApp && id != BrandId.genericWeb;
}

class BrandCatalog {
  static const List<int> _fallbackPalette = [
    0xFF6366F1,
    0xFF0EA5E9,
    0xFF10B981,
    0xFFF59E0B,
    0xFFEC4899,
    0xFF8B5CF6,
    0xFF14B8A6,
    0xFFF97316,
  ];

  /// Resuelve automáticamente la marca oficial a partir del nombre, ruta local o URL.
  static BrandMetadata resolve({
    required String name,
    String targetPath = '',
    String url = '',
    bool isWeb = false,
  }) {
    final hay = '${name.toLowerCase()} ${targetPath.toLowerCase()} ${url.toLowerCase()}';

    bool has(List<String> tokens) => tokens.any((t) => hay.contains(t));

    // Multimedia & Streaming
    if (has(['youtube', 'youtu.be'])) {
      return const BrandMetadata(
        id: BrandId.youtube,
        label: 'YouTube',
        primaryColorHex: 0xFFFF0000,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'YT',
      );
    }
    if (has(['spotify'])) {
      return const BrandMetadata(
        id: BrandId.spotify,
        label: 'Spotify',
        primaryColorHex: 0xFF1DB954,
        foregroundColorHex: 0xFF0A140D,
        monogram: 'S',
      );
    }
    if (has(['twitch'])) {
      return const BrandMetadata(
        id: BrandId.twitch,
        label: 'Twitch',
        primaryColorHex: 0xFF9146FF,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'TW',
      );
    }
    if (has(['netflix'])) {
      return const BrandMetadata(
        id: BrandId.netflix,
        label: 'Netflix',
        primaryColorHex: 0xFFE50914,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'N',
      );
    }
    if (has(['prime video', 'primevideo', 'amazon.com/gp/video'])) {
      return const BrandMetadata(
        id: BrandId.primeVideo,
        label: 'Prime Video',
        primaryColorHex: 0xFF00A8E1,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'PV',
      );
    }
    if (has(['disney+', 'disneyplus', 'disney plus'])) {
      return const BrandMetadata(
        id: BrandId.disneyPlus,
        label: 'Disney+',
        primaryColorHex: 0xFF113CCF,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'D+',
      );
    }
    if (has(['soundcloud'])) {
      return const BrandMetadata(
        id: BrandId.soundcloud,
        label: 'SoundCloud',
        primaryColorHex: 0xFFFF5500,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'SC',
      );
    }
    if (has(['vlc'])) {
      return const BrandMetadata(
        id: BrandId.vlc,
        label: 'VLC',
        primaryColorHex: 0xFFFF8800,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'VLC',
      );
    }

    // Comunicación & Social
    if (has(['discord'])) {
      return const BrandMetadata(
        id: BrandId.discord,
        label: 'Discord',
        primaryColorHex: 0xFF5865F2,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'D',
      );
    }
    if (has(['whatsapp'])) {
      return const BrandMetadata(
        id: BrandId.whatsapp,
        label: 'WhatsApp',
        primaryColorHex: 0xFF25D366,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'WA',
      );
    }
    if (has(['telegram', 't.me'])) {
      return const BrandMetadata(
        id: BrandId.telegram,
        label: 'Telegram',
        primaryColorHex: 0xFF26A5E4,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'TG',
      );
    }
    if (has(['twitter', 'x.com']) || name.trim().toLowerCase() == 'x') {
      return const BrandMetadata(
        id: BrandId.xTwitter,
        label: 'X',
        primaryColorHex: 0xFF111418,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'X',
      );
    }
    if (has(['instagram'])) {
      return const BrandMetadata(
        id: BrandId.instagram,
        label: 'Instagram',
        primaryColorHex: 0xFFE1306C,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'IG',
      );
    }
    if (has(['reddit'])) {
      return const BrandMetadata(
        id: BrandId.reddit,
        label: 'Reddit',
        primaryColorHex: 0xFFFF4500,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'R',
      );
    }

    // Gaming
    if (has(['steam'])) {
      return const BrandMetadata(
        id: BrandId.steam,
        label: 'Steam',
        primaryColorHex: 0xFF1B2838,
        foregroundColorHex: 0xFF66C0F4,
        monogram: 'ST',
      );
    }
    if (has(['epic games', 'epicgames'])) {
      return const BrandMetadata(
        id: BrandId.epicGames,
        label: 'Epic Games',
        primaryColorHex: 0xFF2B2D31,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'EG',
      );
    }
    if (has(['riot', 'valorant', 'league of legends'])) {
      return const BrandMetadata(
        id: BrandId.riotValorant,
        label: 'Riot / Valorant',
        primaryColorHex: 0xFFFF4655,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'V',
      );
    }
    if (has(['minecraft'])) {
      return const BrandMetadata(
        id: BrandId.minecraft,
        label: 'Minecraft',
        primaryColorHex: 0xFF52A535,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'MC',
      );
    }
    if (has(['xbox'])) {
      return const BrandMetadata(
        id: BrandId.xbox,
        label: 'Xbox',
        primaryColorHex: 0xFF107C10,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'XB',
      );
    }
    if (has(['battle.net', 'battlenet', 'blizzard'])) {
      return const BrandMetadata(
        id: BrandId.battleNet,
        label: 'Battle.net',
        primaryColorHex: 0xFF00AEFF,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'BN',
      );
    }
    if (has(['ea app', 'ea desktop', 'electronic arts'])) {
      return const BrandMetadata(
        id: BrandId.eaApp,
        label: 'EA App',
        primaryColorHex: 0xFFFF4747,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'EA',
      );
    }
    if (has(['obs studio', 'obs64', 'obs32']) ||
        name.trim().toLowerCase() == 'obs') {
      return const BrandMetadata(
        id: BrandId.obsStudio,
        label: 'OBS Studio',
        primaryColorHex: 0xFF2C2F36,
        foregroundColorHex: 0xFFF8FAFC,
        monogram: 'OBS',
      );
    }

    // Navegadores & Dev / Productividad (VS Code antes que Visual Studio)
    if (has(['visual studio code', 'vs code', 'vscode', 'code.exe'])) {
      return const BrandMetadata(
        id: BrandId.vsCode,
        label: 'VS Code',
        primaryColorHex: 0xFF007ACC,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'VS',
      );
    }
    if (has(['visual studio'])) {
      return const BrandMetadata(
        id: BrandId.visualStudio,
        label: 'Visual Studio',
        primaryColorHex: 0xFF865FC5,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'VS',
      );
    }
    if (has(['github'])) {
      return const BrandMetadata(
        id: BrandId.github,
        label: 'GitHub',
        primaryColorHex: 0xFF24292F,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'GH',
      );
    }
    if (has(['chatgpt', 'openai'])) {
      return const BrandMetadata(
        id: BrandId.chatgpt,
        label: 'ChatGPT',
        primaryColorHex: 0xFF10A37F,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'AI',
      );
    }
    if (has(['notion'])) {
      return const BrandMetadata(
        id: BrandId.notion,
        label: 'Notion',
        primaryColorHex: 0xFF1F1F1F,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'N',
      );
    }
    if (has(['chrome'])) {
      return const BrandMetadata(
        id: BrandId.chrome,
        label: 'Chrome',
        primaryColorHex: 0xFF4285F4,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'C',
      );
    }
    if (has(['msedge', 'microsoft edge']) ||
        name.trim().toLowerCase() == 'edge') {
      return const BrandMetadata(
        id: BrandId.edge,
        label: 'Edge',
        primaryColorHex: 0xFF0078D7,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'E',
      );
    }
    if (has(['firefox'])) {
      return const BrandMetadata(
        id: BrandId.firefox,
        label: 'Firefox',
        primaryColorHex: 0xFFFF7139,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'FF',
      );
    }
    if (has(['opera'])) {
      return const BrandMetadata(
        id: BrandId.opera,
        label: 'Opera',
        primaryColorHex: 0xFFFA1E4E,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'O',
      );
    }
    if (has(['brave'])) {
      return const BrandMetadata(
        id: BrandId.brave,
        label: 'Brave',
        primaryColorHex: 0xFFFB542B,
        foregroundColorHex: 0xFFFFFFFF,
        monogram: 'B',
      );
    }
    if (has(['powershell', 'terminal', 'windows terminal', 'cmd.exe', 'wt.exe'])) {
      return const BrandMetadata(
        id: BrandId.terminal,
        label: 'Terminal',
        primaryColorHex: 0xFF1E3A8A,
        foregroundColorHex: 0xFF60A5FA,
        monogram: '>_',
      );
    }

    // Fallback determinista y limpio
    final cleanName = name.trim();
    final hash = cleanName.codeUnits.fold<int>(0, (acc, c) => (acc * 31 + c) & 0x7FFFFFFF);
    final color = isWeb
        ? 0xFF0EA5E9
        : _fallbackPalette[hash % _fallbackPalette.length];

    return BrandMetadata(
      id: isWeb ? BrandId.genericWeb : BrandId.genericApp,
      label: cleanName.isNotEmpty ? cleanName : (isWeb ? 'Web' : 'App'),
      primaryColorHex: color,
      foregroundColorHex: 0xFFFFFFFF,
      monogram: _buildMonogram(cleanName, isWeb: isWeb),
    );
  }

  static String _buildMonogram(String name, {required bool isWeb}) {
    final words = name
        .replaceAll(RegExp(r'[^a-zA-Z0-9\s]'), ' ')
        .trim()
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList();
    if (words.isEmpty) return isWeb ? 'W' : 'A';
    if (words.length >= 2) {
      return '${words[0][0]}${words[1][0]}'.toUpperCase();
    }
    final w = words.first;
    return (w.length >= 2 ? w.substring(0, 2) : w).toUpperCase();
  }
}
