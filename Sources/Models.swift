import Foundation

struct ReelfrenProvider: Identifiable, Hashable {
    let id: String
    let label: String

    static let all: [ReelfrenProvider] = [
        .init(id: "blinkdrama", label: "BlinkDrama"),
        .init(id: "dramabox", label: "DramaBox"),
        .init(id: "reelshort", label: "ReelShort"),
        .init(id: "reelshort2", label: "ReelShort 2"),
        .init(id: "goodshort", label: "GoodShort"),
        .init(id: "flickreels", label: "FlickReels"),
        .init(id: "shortmax", label: "ShortMax"),
        .init(id: "netshort", label: "NetShort"),
        .init(id: "flextv", label: "FlexTV"),
        .init(id: "flextv2", label: "FlexTV 2"),
        .init(id: "vigloo", label: "Vigloo"),
        .init(id: "vigloo2", label: "Vigloo 2"),
        .init(id: "rapidtv", label: "RapidTV"),
        .init(id: "rapidtv2", label: "RapidTV 2"),
        .init(id: "dramawave", label: "DramaWave"),
        .init(id: "dramanova", label: "DramaNova"),
        .init(id: "freereels", label: "FreeReels"),
        .init(id: "sereal", label: "Sereal+"),
        .init(id: "melolo", label: "Melolo"),
        .init(id: "pinedrama", label: "PineDrama"),
        .init(id: "shorten", label: "Shorten"),
        .init(id: "happyshort", label: "HappyShort"),
        .init(id: "anamana", label: "Anamana"),
        .init(id: "aniboy", label: "AniBoy"),
        .init(id: "raptdrama", label: "RaptDrama"),
        .init(id: "cubetv", label: "CubeTV"),
        .init(id: "joyreels", label: "JoyReels"),
        .init(id: "joyreels2", label: "JoyReels 2"),
        .init(id: "anyreel", label: "AnyReel"),
        .init(id: "storeel", label: "StoReel"),
        .init(id: "loveshots", label: "LoveShots"),
        .init(id: "momeshort", label: "MomeShort"),
        .init(id: "moreshort", label: "MoreShort"),
        .init(id: "toonshort", label: "ToonShort"),
        .init(id: "sixthshort", label: "SixthShort"),
        .init(id: "soreel", label: "SoReel"),
        .init(id: "minishort", label: "MiniShort"),
        .init(id: "winknovel", label: "WinkNovel"),
        .init(id: "mymuse", label: "My Muse"),
        .init(id: "sarostv", label: "SarosTV"),
        .init(id: "reelai", label: "ReelAI"),
        .init(id: "stardusttv", label: "StarDustTV"),
        .init(id: "reelygo", label: "ReelyGO"),
        .init(id: "tallflix", label: "TallFlix"),
        .init(id: "idrama", label: "iDrama"),
        .init(id: "shortwave", label: "ShortWave"),
        .init(id: "lumidrama", label: "LumiDrama"),
        .init(id: "luminareels", label: "LuminaReels"),
        .init(id: "reelife", label: "Reelife"),
        .init(id: "vibeshort", label: "VibeShort"),
        .init(id: "wetv", label: "WeTV"),
        .init(id: "storyreel", label: "StoryReel"),
        .init(id: "movieboxshorts", label: "MovieBoxShorts"),
        .init(id: "bonustv", label: "BonusTV"),
        .init(id: "moboreels", label: "MoboReels"),
        .init(id: "mydrama", label: "MyDrama"),
        .init(id: "flareflow", label: "FlareFlow"),
        .init(id: "playlet", label: "Playlet"),
        .init(id: "candyjar", label: "CandyJar"),
        .init(id: "readshort", label: "ReadShort"),
        .init(id: "honeytv", label: "HoneyTV"),
        .init(id: "hahip", label: "Hahip"),
        .init(id: "iqiyi", label: "iQIYI")
    ]
}

struct ReelfrenLanguage: Identifiable, Hashable {
    let id: String
    let label: String

    static let all: [ReelfrenLanguage] = [
        .init(id: "en", label: "EN - English"),
        .init(id: "km", label: "KM - Khmer"),
        .init(id: "id", label: "ID - Indonesian"),
        .init(id: "vi", label: "VI - Vietnamese"),
        .init(id: "th", label: "TH - Thai"),
        .init(id: "zh", label: "ZH - Chinese"),
        .init(id: "zh-Hant", label: "ZH-Hant"),
        .init(id: "ko", label: "KO - Korean"),
        .init(id: "ja", label: "JA - Japanese"),
        .init(id: "es", label: "ES - Spanish"),
        .init(id: "pt", label: "PT - Portuguese"),
        .init(id: "fr", label: "FR - French"),
        .init(id: "de", label: "DE - German"),
        .init(id: "ar", label: "AR - Arabic"),
        .init(id: "hi", label: "HI - Hindi"),
        .init(id: "ms", label: "MS - Malay"),
        .init(id: "my", label: "MY - Burmese"),
        .init(id: "fil", label: "FIL - Filipino")
    ]
}

struct ReelfrenSearchItem: Identifiable, Hashable {
    let id: String
    let provider: String
    let title: String
    let cover: String
    let intro: String
    let episodes: Int
    let watchUrl: String
}

struct ReelfrenQuality: Identifiable, Hashable {
    var id: String { value }
    let value: String
    let label: String
}

struct ReelfrenEpisode: Identifiable, Hashable {
    let id: String
    let index: Int
    let title: String
    let url: String
}

struct ReelfrenSeries: Identifiable {
    let id: String
    let provider: String
    let dramaId: String
    let lang: String
    let title: String
    let synopsis: String?
    let poster: String?
    let qualities: [ReelfrenQuality]
    let episodes: [ReelfrenEpisode]
}

enum MergeState: String {
    case idle
    case downloading
    case merging
    case completed
    case error
    case cancelled
}

struct MergeProgress {
    var state: MergeState = .idle
    var completedEps: Int = 0
    var totalEps: Int = 0
    var percent: Double = 0
    var message: String = ""
    var outputURL: URL?
}
