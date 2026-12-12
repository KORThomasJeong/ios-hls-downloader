import SwiftUI

/// 플레이어 설정에 쓰는 UserDefaults 키와 기본값. 플레이어 화면과 설정 화면이 같이 쓴다.
enum PlayerPreferences {
    /// 한 파일(한 회차)이 끝나면 다음 것을 바로 재생한다. 기본 켬.
    static let autoPlayNextKey = "playerAutoPlayNext"
    /// 두 번 탭·좌우로 밀기 한 번에 넘기는 초. 앞으로·뒤로 같은 값을 쓴다.
    static let skipSecondsKey = "playerSkipSeconds"
    static let defaultSkipSeconds = 10
    static let skipSecondsChoices = [5, 10, 15, 30, 60]
}

/// 설정 › 플레이어: 연속 재생, 넘기기 시간.
struct PlayerSettingsSection: View {
    @AppStorage(PlayerPreferences.autoPlayNextKey) private var autoPlayNext = true
    @AppStorage(PlayerPreferences.skipSecondsKey) private var skipSeconds = PlayerPreferences.defaultSkipSeconds

    var body: some View {
        Section {
            Toggle("연속 재생", isOn: $autoPlayNext)
            Picker("넘기기 시간", selection: $skipSeconds) {
                ForEach(PlayerPreferences.skipSecondsChoices, id: \.self) { seconds in
                    Text("\(seconds)초").tag(seconds)
                }
            }
        } header: {
            Text("플레이어")
        } footer: {
            Text(footerText)
        }
    }

    private var footerText: String {
        let skip = "화면 왼쪽·오른쪽을 두 번 탭하거나 좌우로 밀면 \(skipSeconds)초씩 뒤로·앞으로 넘깁니다."
        guard autoPlayNext else { return skip }
        return skip + " 끝까지 보면 다음 파일(또는 다음 회차)을 이어서 재생합니다."
    }
}
