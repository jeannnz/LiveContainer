# 容器钥匙串管理：删除 / 备份 / 恢复

设计文档 · 目标版本 LiveContainer（SwiftUI 分支）

---

## 1. 背景

当前容器数据目录的钥匙串相关能力只有一个"清理钥匙串"按钮，实现在
`LiveContainerSwiftUI/Utilities/LCUtilsExtensions.swift:171`：

```swift
public static func removeAppKeychain(dataUUID label: String) {
    [kSecClassGenericPassword, ...].forEach {
        let status = SecItemDelete([kSecClass as String: $0, "alis": label] as CFDictionary)
        ...
    }
}
```

它按别名（`alis`）删除，而 guest 进程读取时只按访问组（`agrp`）过滤
（`LiveContainer/Tweaks/SecItem.m:42-52`）。两者维度不一致，导致三个已观测缺陷：

| 编号 | 现象 | 根因 |
|---|---|---|
| D1 | `keychainGroupId ≠ 0` 的容器，点"清理钥匙串"后仍保持登录 | 删除请求未带 `kSecAttrAccessGroup`，查询落在默认组（`shared` 基组），条目实际在 `shared.N` |
| D2 | 部分条目永远删不掉 | `SecItem.m:34-37` 在 `errSecParam` 时退回不带 `alis` 的写入，这类条目（`SecKey`/证书常见）无别名可匹配 |
| D3 | 操作无任何反馈 | 删除函数只对非 success/notFound 打日志，UI 无 toast；`errSecItemNotFound` 被当作成功 |

已实测确认的现象（样本：`com.gof.global`，`keychainGroupId = 81`）：把旧
`LCContainerInfo.plist` 覆盖到新数据目录后账号立即恢复，说明凭据完全由 `agrp` 决定，
与目录内容无关。

---

## 2. 目标与非目标

### 目标

- G1：按**访问组**精确删除某个容器的钥匙串条目，覆盖全部 5 个 sec class。
- G2：导出某个访问组的条目为单文件归档，可在另一台设备/另一份同 TeamID 签名的 LC 上导入。
- G3：导入时能正确处理重复条目、只读属性、访问控制。
- G4：在 UI 上如实告知影响面（尤其是组号被多个容器共用时）。
- G5：修掉 D1/D2/D3。

### 非目标（v1 明确不做）

- 不做跨 TeamID 迁移：`agrp` 前缀由签名 TeamID 决定（`xcconfigs/Global.xcconfig:8`），
  不同签名无法构造相同访问组。这是硬前提，不是可以绕过的提示，见 §11。
- 不导出 Secure Enclave 私钥（物理上不可导出）。
- 不导出 Secure Enclave 私钥（`kSecAttrTokenIDSecureEnclave`，物理上无外部表示），仅计数提示。
- 不还原系统只读属性：`cdat`/`mdat`（导入时重建为当时时间）、`musr`/`sha1`/`tomb`（系统托管）。
- 不做 iCloud 同步语义的还原。
- 不做加密（见 §8 风险，明示由使用者承担）。

---

## 3. 核心语义决策

**作用域一律用访问组（`agrp`），不用容器名（`alis`）。**

理由：

1. 与读取路径一致，能覆盖全部条目，包括没有 `alis` 的（修掉 D2）。
2. `alis` 是写入时的附属信息，可被 App 自身覆盖（App 若在 `SecItemAdd` 里自带
   `kSecAttrAlias`，LC 的注入会被覆盖），不可靠。
3. 组号是 `LCContainerInfo.plist` 里的显式字段，是容器身份的一部分。

**代价**：一个组可能被多个容器共用，操作会波及它们。必须在 UI 上暴露：

- `keychainGroupId == 0` 的 legacy 容器，全部共享无后缀基组 → 影响面可能极大。
- 新建容器只避开**同一 App** 已用的组号（`LCAppSettingsView.swift:508-533`），
  跨 App 的组号碰撞是可能的。

因此所有写操作前需执行 `groups()` 统计，得到"该组当前关联的容器清单"，并在确认弹窗中列出。

### 访问组字符串构造

```swift
// 与 LiveContainer/Tweaks/SecItem.m:122-128 保持完全一致
func accessGroup(for groupId: Int) -> String {
    let team = LCSharedUtils.teamIdentifier()
    return groupId == 0
        ? "\(team).com.kdt.livecontainer.shared"
        : "\(team).com.kdt.livecontainer.shared.\(groupId)"
}
```

`teamIdentifier` 取自 `com.apple.developer.team-identifier`，失败时回退到钥匙串探测
（`LiveContainer/LCSharedUtils.m:16-54`）。该值必须与 `entitlements.xml` 里
`$(AppIdentifierPrefix)` 展开后一致，共 128 个组（`shared` 至 `shared.127`）。

---

## 4. 数据模型与接口

新增文件：`LiveContainerSwiftUI/Models/LCKeychainStore.swift`

```swift
struct LCKeychainGroupSummary {
    let groupId: Int          // 0...127
    let accessGroup: String
    let itemCount: Int        // 5 个 class 合计
    let containerNames: [String]   // 关联的容器 folderName（可能为空 = 孤儿组）
    let hasSecureEnclaveOnlyItems: Bool  // 存在不可导出密钥
}

struct LCKeychainItem {
    let secClass: String      // "genp" / "inet" / "cert" / "keys" / "idnt"
    let attributes: [String: Any]   // 已过滤，可直接回写
    let data: Data?
    let migratable: Bool      // false = Secure Enclave / 无外部表示
}

struct LCKeychainArchive {
    var version: Int          // 1
    var exportedAt: Date
    var teamIdentifier: String
    var sourceGroupId: Int
    var containerName: String
    var appIdentifier: String?
    var items: [LCKeychainItem]
}

struct LCKeychainImportReport {
    var added: Int
    var updated: Int
    var skipped: Int
    var failed: [(cls: String, service: String?, account: String?, status: OSStatus)]
}
```

```swift
final class LCKeychainStore {
    static let shared = LCKeychainStore()

    /// 枚举 128 个组，返回非空组。异步执行，约 640 次 SecItemCopyMatching。
    func groups() async -> [LCKeychainGroupSummary]

    func items(inGroupId id: Int) throws -> [LCKeychainItem]

    /// 按组删除，返回删除条数。修掉 D1/D2。
    @discardableResult
    func delete(groupId: Int) throws -> Int

    func export(groupId: Int, containerName: String, appIdentifier: String?) throws -> LCKeychainArchive

    /// targetGroupId 允许与 sourceGroupId 不同（支持"把 A 的凭据灌到 B"）
    func importArchive(_ archive: LCKeychainArchive, targetGroupId: Int) throws -> LCKeychainImportReport

    /// 导入前预检：TeamID 一致性、目标组权限、条目统计、不可迁移项
    func preflight(archive: LCKeychainArchive, targetGroupId: Int) -> LCKeychainPreflight

    /// 全部 128 组，仅用于设置页的"清空所有钥匙串"
    @discardableResult
    func deleteAll() throws -> Int
}

struct LCKeychainPreflight {
    var teamIdMatches: Bool          // 归档 teamIdentifier == 当前
    var targetGroupAccessible: Bool  // 该组在签名 profile 内
    var migratableCount: Int
    var nonMigratableCount: Int
    var warnings: [String]
}
```

> `preflight` 是跨设备场景的关键闸门：它必须在写任何条目之前跑完，
> 否则会出现"导入了 3 条、第 4 条报 missingEntitlement、剩下的全失败"的半残状态。

### 删除实现（P0 范围）

```swift
func delete(groupId: Int) throws -> Int {
    let agrp = accessGroup(for: groupId)
    var total = 0
    for cls in [kSecClassGenericPassword, kSecClassInternetPassword,
                kSecClassCertificate, kSecClassKey, kSecClassIdentity] {
        let query: [String: Any] = [
            kSecClass as String: cls,
            kSecAttrAccessGroup as String: agrp,
        ]
        let status = SecItemDelete(query as CFDictionary)
        switch status {
        case errSecSuccess:      total += 1      // 无法拿到精确条数，用 class 计数近似
        case errSecItemNotFound: continue
        case errSecMissingEntitlement:
            throw LCKeychainError.missingEntitlement(agrp)
        default:
            throw LCKeychainError.deleteFailed(cls as String, status)
        }
    }
    return total
}
```

> 注：`SecItemDelete` 不返回受影响条数。若需要精确计数，先在 `items(inGroupId:)` 里数一遍。
> UI 文案建议用"已清空该访问组（5 类均无残留）"而非"删除 N 条"。

---

## 5. 实现要点

### 5.1 权限探测

沿用 `LiveContainer/Tweaks/SecItem.m:139-143` 的思路：用一个不存在的条目查询目标组，
若返回 `errSecMissingEntitlement` 则该组不可用。免费签名/受限 profile 可能不含全部 128 组，
UI 需把不可用组置灰并说明原因。

### 5.2 枚举查询

```swift
let query: [String: Any] = [
    kSecClass as String: cls,
    kSecAttrAccessGroup as String: agrp,
    kSecMatchLimit as String: kSecMatchLimitAll,
    kSecReturnAttributes as String: true,
    kSecReturnData as String: true,     // keys/cert/identity 不支持，见 5.4
]
```

注意 `kSecMatchLimitAll` + `kSecReturnData` 的组合在条目较多时可能较重（内存），
单个组的规模通常在数十条量级，可接受。

### 5.3 属性过滤表

导出时需剔除不可回写属性，否则 `SecItemAdd` 直接 `errSecParam`。

| 属性 | 处理 |
|---|---|
| `kSecAttrCreationDate` | 丢弃 |
| `kSecAttrModificationDate` | 丢弃 |
| `kSecAttrAccessGroup` | 丢弃，导入时按 `targetGroupId` 重建 |
| `kSecAttrServer` / `kSecAttrPort` / `kSecAttrProtocol` / `kSecAttrAuthenticationType` | 保留（`inet`） |
| `kSecAttrService` / `kSecAttrAccount` / `kSecAttrGeneric` | 保留（主键） |
| `kSecAttrAccessible` | 保留 |
| `kSecAttrAccessControl` | 用 `SecAccessControlCopyData`（dlsym）序列化为 `accessControlData` 写入归档，导入时 `SecAccessControlCreateFromData` 还原并作为 `kSecAttrAccessControl` 写回（此时不再传 `pdmn`，两者互斥）。仅当符号不可用时才回退为丢弃 `accc`+`pdmn` 并记 `strippedAccessControlCount` |
| `kSecAttrSynchronizable` | 保留原值（导出查询默认只返回非同步条目，`sync` 为 0/缺失） |
| `kSecAttrAlias` (`alis`) | 保留原值；若为空，导入时补写为目标容器名（顺带修 D2 的历史遗留） |

### 5.4 分 class 的差异

| class | 导出 | 说明 |
|---|---|---|
| `genp` | 支持 | 账号密码、token；`v_Data` 原文 + 全部可写属性 + `accc` |
| `inet` | 支持 | 同上，带 server/port/protocol/path/authType |
| `cert` | 支持 | `kSecReturnData` 取 DER（不支持时用 `kSecReturnRef` + `SecCertificateCopyData` 回退）；导入用 `SecItemAdd(kSecValueData: DER)`，重复则 skip |
| `keys` | 支持 | `kSecReturnAttributes` 取属性，`SecKeyCopyExternalRepresentation` 取外部表示；导入 `SecKeyCreateWithData(type/kcls/bsiz)` 再生 `SecKeyRef` 后 `SecItemAdd(kSecValueRef)`；重复则按 `atag/kcls/type` 删除重建。Secure Enclave 私钥无外部表示，计入 `nonMigratableCount` |
| `idnt` | 不单独导出 | 是 cert + key 的组合引用；两半都恢复后由系统自动重现，只计数不计缺失 |

删除覆盖全部 5 类。除 Secure Enclave 私钥外，其余条目都会进入归档；
真正未能导出的条目计入 `nonMigratableCount`，归档 header 置 `hasNonMigratableItems = true`。

### 5.5 导入去重

主键视 class 而定：`genp`/`inet` 用 `(service, account)`，`cert` 用 `(certType, certEncoding)`。
流程：

1. 用主键 + `targetGroupId` 构造查询，先 `SecItemDelete`（不存在则忽略）。
2. `SecItemAdd`（属性表 + `agrp` + data）。
3. 若 `errSecDuplicateItem`（并发或主键判定差异），改用 `SecItemUpdate`。
4. 每条结果记入 report，不因单条失败中断整体。

### 5.6 前台与锁定状态

`kSecAttrAccessibleWhenUnlocked` 的条目在设备锁定时不可读。`import`/`export`
只在 App 前台执行即可满足；若返回 `errSecInteractionNotAllowed`，提示用户解锁后重试，
不要当成"组为空"。

---

## 6. 归档文件格式

二进制 plist，扩展名 `.lckc`（LiveContainer KeyChain）。

```
{
  version: 1
  exportedAt: Date
  teamIdentifier: "XXXXXXXXXX"
  sourceGroupId: 81
  containerName: "28E8A67D-700B-41A4-A2D7-028A6216932A"
  appIdentifier: "com.gof.global"
  hasNonMigratableItems: false
  items: [
    {
      secClass: "genp"
      attributes: { svce: "...", acct: "...", pdmn: "ak", ... }
      data: <Data>
      migratable: true
    }
  ]
}
```

导入前校验 `teamIdentifier == 当前 teamIdentifier`，不一致直接拒绝并给出明确原因
（这是"同一份签名"的硬约束，不是可以绕过的提示）。

---

## 7. UI 设计

### 7.1 容器详情页（`LCContainerView.swift`）

现有三个红色按钮上方新增一个 Section「钥匙串」：

```
钥匙串
  访问组      com.kdt.livecontainer.shared.81
  条目数      12
  共用容器    仅当前容器
  ────────────────────────────
  [备份钥匙串]      [恢复钥匙串]
  [清空本组钥匙串]  (destructive)
```

- 组号显示为 `.shared.81` 形式，比裸数字更易与 `keychain.db` 对照排查。
- 共用容器 > 1 时，行变为警示色，并在确认弹窗列出全部容器名。
- `keychainGroupId == 0` 时额外提示"legacy 共享组，影响所有未升级的容器"。

### 7.2 设置页

「数据管理」下新增「钥匙串管理」：列出全部非空组（组号 / 条目数 / 关联容器），
支持逐组备份、恢复、清空，以及顶部的"清空全部"。

### 7.3 文案要点

- 备份：`将导出 N 条凭据为明文文件，任何拿到该文件的人都可能登录你的账号。`
- 恢复：`将覆盖目标访问组中同名的 N 条凭据，此操作不可撤销。`
- 清空：`影响该访问组下所有容器（当前 N 个）。`

### 7.4 现有缺陷的顺带修复

| 缺陷 | 修复位置 |
|---|---|
| D1 未带 agrp | §4 `delete(groupId:)` |
| D2 无 alis 条目漏删 | 改为按组删除即自动覆盖；导入时补写 `alis` |
| D3 无反馈 | 三个按钮统一走 `AlertHelper`，成功/失败均回显 |
| `removeContainer` 不清理 `appDataFolderNames` | `LCContainerView.swift:266-285` 增加同步，或改为删除后刷新列表 |

---

## 8. 风险

**不加密的后果**（本版决定的直接结果）：

归档文件是**明文凭据包**。`genp`/`inet` 条目的 `data` 字段就是密码或 OAuth token 原文，
用 `plutil -p` 即可读出。因此：

1. 归档不得写入 `Documents/`（会通过 iTunes File Sharing / 文件 App 暴露），
   应写入临时目录并在导出后提示用户立即移走。
2. 建议把入口限制在开发者模式（`SharedModel.developerMode`）下显示。
3. 恢复时的 `ThisDeviceOnly` 语义被绕过：本质是重新 `SecItemAdd`，
   等于把"仅本设备"的凭据搬到任意设备。UI 需明示。

**其他风险**：

- 组号碰撞导致跨 App 凭据泄露（导入到错误的 `targetGroupId`）。导入 UI 默认选中
  归档的 `sourceGroupId`，修改需二次确认。
- 128 组全量枚举在低端设备上可能耗时（约 640 次调用），需异步 + 进度提示。

---

## 9. 实施顺序

| 阶段 | 内容 | 改动面 | 风险 |
|---|---|---|---|
| P0 | `removeAppKeychain` 改为按组删除；`cleanUpKeychain` 加回显 | `LCUtilsExtensions.swift`、`LCContainerView.swift`，约 40 行 | 低 |
| P1 | `LCKeychainStore` 的 `groups()` / `items()` / `delete()`；容器页与设置页入口 | 新增 1 文件 + 2 处 UI | 中 |
| P2 | 导出/导入（`genp` + `inet`）、归档格式、导入报告 | 新增 2 文件 + UI | 中高 |

P0 可独立合入，直接解决用户已遇到的问题（`shared.81` 清不掉）。

---

## 10. 验收用例

样本可用真实的 `com.gof.global` 容器（`keychainGroupId = 81`）。

| 编号 | 步骤 | 预期 |
|---|---|---|
| T1 | 对 81 组容器执行"清空本组钥匙串"，重启 App | 要求重新登录 |
| T2 | 清空后把旧 `LCContainerInfo.plist` 拷入另一个新容器 | 仍为未登录（组内已空） |
| T3 | 备份 81 组 → 清空 → 恢复 → 启动 | 恢复登录；report.added == 备份条数 |
| T4 | 备份 81 组 → 恢复到组 82 的容器 | 登录成功，且 `agrp` 为 `.shared.82` |
| T5 | 对 legacy 组 0 执行清空 | 弹窗列出所有受影响容器后才能继续 |
| T6 | 在组为空时执行清空 | 提示"无条目"，不报错 |
| T7 | 导入含 `synchronizable=true` 的归档 | 条目被写入但不带同步位 |
| T8 | 导入 TeamID 不匹配的归档 | 明确拒绝，提示原因 |
| T9 | 设备锁定状态下执行备份 | 提示解锁重试，不返回空集 |
| T10 | 对含 Secure Enclave 密钥的组备份 | 成功，但 `hasNonMigratableItems = true` 且 UI 有提示 |
| T11 | A 机备份 → B 机（同 TeamID）导入到 B 容器自己的组号 → 启动 | 直接为登录态，`report.added == 归档条数` |
| T12 | 同 T11，但强制导入到归档的 `sourceGroupId`，而 B 容器 plist 是另一个组 | 导入报错或导入后 App 读不到；用于验证"目标组必须跟随容器 plist" |
| T13 | 用不同 TeamID 签名的 B 机导入 | `preflight.teamIdMatches = false`，拒绝且文案说明原因 |
| T14 | 两台设备统一 spoof IDFV 为同一 UUID 后迁移 | 不触发设备异常风控（需真实服务端验证） |

---

## 11. 跨设备迁移操作手册（首要场景）

目标：A 机登录账号 → 导出 → B 机导入 → 直接可用，无需重新登录。

这是本功能存在的根本原因：容器目录可以整体拷贝，匙串不行。目录迁移后
App 能看到旧的 `deviceId`、偏好、存档，但拿不到 token，表现为"数据都在，但要求重新登录"。
把这一半补齐，迁移才完整。

### 11.1 三个前提

| 前提 | 判定方法 | 不满足时 |
|---|---|---|
| 两台设备上的 LC 由**同一 TeamID** 签名 | 比对两边 `LCContainerInfo.plist` 生效的 `agrp`，即 `<TeamID>.com.kdt.livecontainer.shared.N` 的前缀 | 硬失败。`SecItemAdd` 会返回 `errSecMissingEntitlement`，无解，只能换同签名包 |
| B 的签名 profile 允许**目标访问组** | `preflight.targetGroupAccessible` | 降级：把 B 容器的 `keychainGroupId` 改为 `0`，导入到基组 |
| token 未过期，且服务端未绑定设备特征 | 看归档时间与 `session_expire_ts`；跨机实测 | 过期需回 A 重新登录后再导；绑定设备见 11.4 |

关于第三条，有一份可直接引用的实测证据：在**同一台设备**上用空目录 + 只替换
`LCContainerInfo.plist`，游戏即可恢复登录（无任何偏好文件）。这说明凭据本身能独立生效，
不依赖 `com.gof.global.plist` 里的会话状态。剩下唯一的变量就是 IDFV。

### 11.2 A 机（导出侧）

1. **（建议先做）固定 IDFV。** 容器详情页打开 `spoofIdentifierForVendor`，
   填入一个固定 UUID 并保存，启动一次确认仍为登录态。
   这一步会改变 A 的 IDFV，若游戏做设备风控，可能触发一次重新验证——所以要在
   导出**之前**完成并确认稳定。
2. 容器详情页 →「备份钥匙串」→ 得到 `.lckc`。
3. **不要**单独导出 `LCContainerInfo.plist` 用于 B。组号是设备本地概念，
   B 会用自己的号（见 11.3）。
4. 导出容器目录（可选，用于携带 `deviceId`/`identifyId`/偏好/存档）。
5. 传输到 B。`.lckc` 是明文凭据包，传输通道自选但不要留在共享目录。

### 11.3 B 机（导入侧）

1. 安装**同一 TeamID** 的 LC，以及同一份 IPA。
2. 启动一次，让 LC 生成容器并分配组号，记下这个 `keychainGroupId`（容器页可见）。
3. 若采用"目录 + 钥匙串"完整迁移：把 A 的容器内容覆盖进 B 的容器目录，
   **保留 B 自己的 `LCContainerInfo.plist`**。
   保留它的理由是：组号留在 B 本地，导入目标与容器声明天然一致，
   不必依赖 B 的签名是否允许 A 的那个组号（例如 81）。
4. 容器详情页 →「恢复钥匙串」→ 选 `.lckc`。
   **目标组默认取当前容器的 `keychainGroupId`，不是归档里的 `sourceGroupId`。**
   这一点是整个跨设备流程能否成功的关键：归档里的 81 只是 A 机的历史值，
   B 机不需要、也未必有权限使用它。
5. `preflight` 通过后执行导入，查看报告（added / updated / skipped / failed）。
6. 启动 App。

### 11.4 设备指纹：仅迁钥匙串可能还不够

如果导入后能进游戏但很快被踢、或提示"登录异常/设备异常"，说明服务端绑定了
设备特征。按优先级处理：

1. **IDFV**：两台设备的容器都开启 `spoofIdentifierForVendor` 且填**同一个 UUID**
   （`LCBootstrap.m:610-620` → `IDFV.m:16-20` 直接替换
   `deviceIdentifierForVendor` 的返回值）。这是唯一能在跨设备场景下对齐的硬件无关标识。
2. **`deviceId` / `identifyId`**：来自容器内的偏好与埋点文件
   （如 `Library/thinking-*-deviceId.plist`、`Library/Preferences/*.plist`），
   随目录迁移即可带过去。
3. **IDFA**：LC 未做伪装，通常为全零，一般不影响登录。

因此推荐做法是**目录 + 钥匙串 + 统一 IDFV** 三件一起做，单独导钥匙串只适用于
服务端仅校验 token 的 App。

### 11.5 失败对照

| 现象 | 原因 | 处理 |
|---|---|---|
| 导入报 `errSecMissingEntitlement` | B 的 profile 不含该组 | 目标组降级为 `0`，同时把容器 plist 的 `keychainGroupId` 改为 `0` |
| 报告全 0 条，提示无条目 | 设备锁定导致 `errSecInteractionNotAllowed`，或该 App 不用 `genp`/`inet` | 解锁后重试；检查 `hasNonMigratableItems` |
| 导入成功但仍要求登录 | 目标组 ≠ 容器声明的组 | 用 `groups()` 核对哪个组有条目，改正 plist |
| 能登录，几分钟后被踢 | 服务端绑定 IDFV / deviceId | 见 11.4 |
| B 上出现一个新账号 | 归档条目落在错误的组，App 读不到，走了游客流程 | 同上 |
| 恢复后 A 机掉登录 | 部分服务端只允许单会话 | 属预期，跨设备同账号多端登录由服务端策略决定 |

### 11.6 对实现的额外要求

- 归档中的 `sourceGroupId` **只用于展示与提示**（"该备份来自 A 机的 `.shared.81`"），
  绝不作为导入的默认目标。
- 导入成功后回写 `alis` 为目标容器名，使后续按名排查仍然有效。
- 导入报告必须逐条给出 `OSStatus`，因为跨设备失败最常见的是
  "前几条成功、后几条 entitlement 拒绝"，静默整体失败会掩盖问题。

---

## 12. 未决问题

1. **是否要给归档加最小完整性校验**（不含加密，仅 CRC/长度），避免静默截断。
2. **删除是否需要更细粒度**：目前按组全清；若将来需要"只删某 App 的条目"，
   需回到 `alis`，但要先解决 D2。可选方案：删除时 `alis` 与 `agrp` 同时匹配。
3. **是否暴露 `targetGroupId` 修改入口**：方便"把旧容器凭据灌到新容器"，
   但这正是凭据跨容器复制的通道，建议只在开发者模式下允许。

---

## 13. v1 实现落地

已按 §4–§7 实现（不加密、按访问组作用域）。新增文件位于 `LiveContainerSwiftUI`（同步文件组，无需改 pbxproj）：

| 文件 | 内容 |
|---|---|
| `Models/LCKeychainStore.swift` | 访问组解析、`summaries()`、`delete()`、`export()`、`importArchive()`、`preflight()`、归档编解码 |
| `Views/AppList/AppSettings/LCContainerKeychainView.swift` | 容器详情页 →「钥匙串」：组信息、条目列表、导出 / 查看备份 / 恢复备份 |
| `Views/AppList/AppSettings/LCKeychainBackupViewer.swift` | `.lckc` 备份文件只读查看器（元信息 + 条目列表 + 数据大小） |

改动既有文件：

- `LCContainerView.swift`：新增「钥匙串」入口；`cleanUpKeychain()` 改为按访问组删除
  （原按 `alis` 的实现保留在 `LCUtils.removeAppKeychain` 未动，其它两个调用点行为不变），
  并在成功/失败后给出回显。
- `Resources/Localizable.xcstrings`：新增 29 条 `lc.keychain.*`（en / zh-Hans）。

实现约定：

- 作用域一律用 `agrp`，`targetGroupId` 取当前容器的 `keychainGroupId`（不是归档的 `sourceGroupId`）。
- 导出覆盖 `genp` / `inet` / `cert` / `keys`，`idnt` 由 cert+key 派生不单独存储。
  带 `kSecAttrAccessControl`（`accc`）的条目用 `SecAccessControlCopyData` 原样写入
  `LCKeychainItem.accessControlData`，导入时 `SecAccessControlCreateFromData` 还原并作为
  `kSecAttrAccessControl` 写回（此时移除 `pdmn`）；仅符号不可用时退化为丢弃 `accc`+`pdmn`，
  记录 `strippedAccessControlCount` 并在查看器橙色提示。
- 密钥：`SecKeyCopyExternalRepresentation` 导出外部表示，`SecKeyCreateWithData` 还原；
  Secure Enclave 私钥无法导出，计入 `nonMigratableCount`。
- 证书：DER 存 `data`；`idnt` 自动重现。
- 导出为空时抛 `nothingExportable(detail)`，detail 含各类计数、`aclStripped`、`serializationFailed`
  与第一条返回的属性键，同时 `NSLog("[LC] keychain export empty: ...")` 便于控制台排查。
- 导入：`SecItemAdd` → 遇 `errSecDuplicateItem` 按主键 `SecItemUpdate`；`alis` 缺失时回填为目标
  容器 `folderName`；TeamID 不一致在 `preflight` 阶段直接拒绝。
- 备份文件名 `<容器名>-keychain.lckc`，写在临时目录后经系统分享面板导出，不落 Documents。
- 调试视图：容器页「本访问组的条目」与备份查看器均按属性原名（`svce`/`acct`/`pdmn`/`alis`/
  `cdat`/`mdat` 等）逐行展示，并读取 `v_Data` 以 UTF-8 文本（不可打印时回退为 hex）显示；
  查询带 `kSecReturnData`，遇 `errSecInteractionNotAllowed` 时回退为仅属性并标注
  `(blocked by access control)`。长文本截断到 2000 字符，文本支持长按复制。

未做（与 §2 一致）：加密、证书/密钥/身份导出、完整性校验、跨 TeamID、开发者模式门控。
