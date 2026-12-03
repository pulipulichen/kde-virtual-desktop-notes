import QtQuick 2.15
import QtQuick.Controls 2.15 as Controls
import QtQuick.Layouts 1.15
import org.kde.taskmanager 0.1 as TaskManager
import org.kde.plasma.core 2.0 as PlasmaCore
import org.kde.plasma.plasmoid 2.0
import "DesktopPalette.js" as DesktopPalette

ColumnLayout {
    id: settings
    spacing: 12

    property alias cfg_noteWidth: widthSpin.value
    property alias cfg_showDesktopName: showName.checked
    property alias cfg_desktopNameOnly: nameOnly.checked
    property alias cfg_autoResetDesktopNames: autoResetDesktopNames.checked
    // Persist only visual overrides, not session-only note content.
    property string cfg_desktopColors: "{}"

    property string selectedDesktopKey: ""
    property string selectedForegroundOverride: ""
    property string selectedBackgroundOverride: ""
    property string selectedTitleOverride: ""
    property string selectedNoteOverride: ""

    property bool resetAllPending: false
    property string resetAllCommand: ""
    property int resetAllCount: 0
    property string resetAllMessage: ""
    property bool resetAllFailed: false

    // Until this project has translation catalogs, provide the four languages
    // for this feature using Qt UI language (or locale as a fallback).
    function resetText(en, tw, cn, ja) {
        var lang = String(Qt.uiLanguage || Qt.locale().name).replace(/-/g, "_").toLowerCase()
        if (/^zh_(tw|hk|mo|hant)(_|$)/.test(lang)) return tw
        if (/^zh(_|$)/.test(lang)) return cn
        if (/^ja(_|$)/.test(lang)) return ja
        return en
    }

    readonly property var desktopChoices: {
        var choices = []
        var ids = desktopInfo.desktopIds || []
        var names = desktopInfo.desktopNames || []
        for (var i = 0; i < ids.length; i++) {
            var name = names.length > i ? String(names[i]).trim() : ""
            choices.push({
                key: String(ids[i]),
                number: i + 1,
                label: name.length ? name : qsTr("Desktop %1").arg(i + 1)
            })
        }
        if (choices.length === 0) {
            var id = desktopInfo.currentDesktop
            choices.push({
                key: id === undefined || id === null || String(id) === ""
                     ? "__unknown__" : String(id),
                number: 1,
                label: qsTr("Current desktop")
            })
        }
        return choices
    }
    readonly property int selectedDesktopNumber: {
        for (var i = 0; i < desktopChoices.length; i++) {
            if (desktopChoices[i].key === selectedDesktopKey)
                return desktopChoices[i].number
        }
        return 1
    }
    readonly property var selectedPreset: DesktopPalette.forIndex(selectedDesktopNumber - 1)
    readonly property string selectedForegroundColor: DesktopPalette.isHexColor(selectedForegroundOverride)
            ? selectedForegroundOverride : selectedPreset.foreground
    readonly property string selectedBackgroundColor: DesktopPalette.isHexColor(selectedBackgroundOverride)
            ? selectedBackgroundOverride : selectedPreset.background
    readonly property string selectedTitleColor: DesktopPalette.isHexColor(selectedTitleOverride)
            ? selectedTitleOverride : selectedForegroundColor
    readonly property string selectedNoteColor: DesktopPalette.isHexColor(selectedNoteOverride)
            ? selectedNoteOverride : selectedForegroundColor

    TaskManager.VirtualDesktopInfo {
        id: desktopInfo
    }

    // Use the same trusted executable helper as main.qml; changes affect KWin
    // immediately rather than waiting for the configuration page's Apply.
    PlasmaCore.DataSource {
        id: resetSource
        engine: "executable"
        connectedSources: []
        onNewData: {
            if (sourceName === settings.resetAllCommand) {
                var succeeded = Number(data["exit code"]) === 0
                settings.resetAllCommand = ""
                settings.resetAllFailed = !succeeded
                if (succeeded) {
                    // Commit directly to the live applet configuration, not a
                    // cfg_ draft. Apply/Cancel must not revert this operation.
                    // Only clear icons after every KWin rename succeeds.
                    try {
                        plasmoid.configuration.desktopIcons = "{}"
                        if (String(plasmoid.configuration.desktopIcons) !== "{}")
                            throw new Error("desktopIcons")
                        settings.resetAllMessage = settings.resetText(
                            qsTr("Reset %1 virtual desktop name(s) and cleared all icons."),
                            "已重設 %1 個虛擬桌面名稱並清除所有圖示。",
                            "已重置 %1 个虚拟桌面名称并清除所有图标。",
                            "%1 個の仮想デスクトップ名をリセットし、すべてのアイコンを消去しました。").arg(settings.resetAllCount)
                    } catch (error) {
                        settings.resetAllFailed = true
                        settings.resetAllMessage = settings.resetText(
                            qsTr("Names were reset, but icons could not be cleared."),
                            "名稱已重設，但無法清除圖示。",
                            "名称已重置，但无法清除图标。",
                            "名前はリセットされましたが、アイコンを消去できませんでした。")
                    }
                } else {
                    var error = String(data["stderr"] || "").trim()
                    settings.resetAllMessage = settings.resetText(
                        qsTr("Could not reset all desktop names. Some names may have changed; icons were kept."),
                        "無法重設所有桌面名稱。部分名稱可能已變更；圖示已保留。",
                        "无法重置所有桌面名称。部分名称可能已更改；图标已保留。",
                        "すべての名前をリセットできませんでした。一部の名前は変更された可能性があります。アイコンは保持されました。")
                    if (error.length)
                        settings.resetAllMessage += "\n" + error
                }
                settings.resetAllPending = false
                resetNamesConfirmation.close()
            }
            disconnectSource(sourceName)
        }
    }

    // Keep the configuration page alive while the modal batch is running.
    Connections {
        target: configDialog
        function onClosing(event) {
            if (settings.resetAllPending)
                event.accepted = false
        }
    }

    function shellQuote(value) {
        return "'" + String(value).replace(/'/g, "'\\''") + "'"
    }

    function helperCommand(action, args) {
        var fileUrl = String(Qt.resolvedUrl("../scripts/desktop-control.sh"))
        if (fileUrl.indexOf("file://") !== 0)
            return ""
        var command = "bash " + shellQuote(decodeURIComponent(fileUrl.substring(7)))
                + " " + shellQuote(action)
        for (var i = 0; i < args.length; i++)
            command += " " + shellQuote(args[i])
        return command
    }

    function resetAllDesktopNames() {
        if (resetAllPending)
            return

        // Capture the current ordered IDs (numeric on X11, UUIDs on Wayland).
        var ids = desktopInfo.desktopIds || []
        if (!ids.length) {
            resetAllFailed = true
            resetAllMessage = resetText(qsTr("No virtual desktops were found."),
                "找不到虛擬桌面。", "找不到虚拟桌面。", "仮想デスクトップが見つかりません。")
            resetNamesConfirmation.close()
            return
        }
        var args = []
        for (var i = 0; i < ids.length; i++) {
            args.push(String(ids[i]))
            args.push(String(i + 1))
        }
        var command = helperCommand("reset-all", args)
        if (!command) {
            resetAllFailed = true
            resetAllMessage = resetText(qsTr("Cannot locate the KDE virtual desktop helper."),
                "找不到 KDE 虛擬桌面輔助程式。", "找不到 KDE 虚拟桌面辅助程序。",
                "KDE 仮想デスクトップのヘルパーが見つかりません。")
            resetNamesConfirmation.close()
            return
        }
        resetAllCount = ids.length
        resetAllMessage = ""
        resetAllFailed = false
        resetAllCommand = command
        resetAllPending = true
        resetSource.connectSource(command)
    }

    function readColorMap() {
        try {
            var parsed = JSON.parse(cfg_desktopColors || "{}")
            return parsed && typeof parsed === "object" && !Array.isArray(parsed)
                    ? parsed : {}
        } catch (error) {
            return {}
        }
    }

    function loadSelectedColors() {
        var entry = readColorMap()[selectedDesktopKey] || {}
        selectedForegroundOverride = DesktopPalette.isHexColor(entry.foreground) ? entry.foreground : ""
        selectedBackgroundOverride = DesktopPalette.isHexColor(entry.background) ? entry.background : ""
        selectedTitleOverride = DesktopPalette.isHexColor(entry.title) ? entry.title : ""
        selectedNoteOverride = DesktopPalette.isHexColor(entry.note) ? entry.note : ""
    }

    function syncDesktopSelection() {
        var index = -1
        for (var i = 0; i < desktopChoices.length; i++) {
            if (desktopChoices[i].key === selectedDesktopKey) {
                index = i
                break
            }
        }
        if (index === -1) {
            var active = String(desktopInfo.currentDesktop)
            for (var j = 0; j < desktopChoices.length; j++) {
                if (desktopChoices[j].key === active) {
                    index = j
                    break
                }
            }
            if (index === -1)
                index = 0
            selectedDesktopKey = desktopChoices[index].key
        }
        desktopSelect.currentIndex = index
    }

    function setColor(role, value) {
        if (!selectedDesktopKey)
            return
        if (value !== "" && !DesktopPalette.isHexColor(value))
            return

        var map = readColorMap()
        var entry = map[selectedDesktopKey] || {}
        if (value === "")
            delete entry[role]
        else
            entry[role] = value.toUpperCase()

        // A shared foreground choice supersedes historical per-text-role colors.
        if (role === "foreground") {
            delete entry.title
            delete entry.note
        }

        if (Object.keys(entry).length === 0)
            delete map[selectedDesktopKey]
        else
            map[selectedDesktopKey] = entry

        cfg_desktopColors = JSON.stringify(map)
        loadSelectedColors()
    }

    function applyPreset(index) {
        if (!selectedDesktopKey)
            return
        var chosen = DesktopPalette.forIndex(index)
        var map = readColorMap()
        map[selectedDesktopKey] = {
            foreground: chosen.foreground,
            background: chosen.background
        }
        cfg_desktopColors = JSON.stringify(map)
        loadSelectedColors()
    }

    function resetSelectedColors() {
        var map = readColorMap()
        delete map[selectedDesktopKey]
        cfg_desktopColors = JSON.stringify(map)
        loadSelectedColors()
    }

    onSelectedDesktopKeyChanged: loadSelectedColors()
    onCfg_desktopColorsChanged: loadSelectedColors()
    onDesktopChoicesChanged: Qt.callLater(syncDesktopSelection)
    Component.onCompleted: syncDesktopSelection()

    Controls.Label {
        text: qsTr("Panel widget width (pixels)")
    }

    Controls.SpinBox {
        id: widthSpin
        from: 80
        to: 900
        stepSize: 10
        editable: true
        value: 100
        Layout.preferredWidth: 180
    }

    Controls.CheckBox {
        id: nameOnly
        text: qsTr("Show only the virtual desktop name (hide notes)")
        checked: true
    }

    Controls.CheckBox {
        id: showName
        text: qsTr("Show the current virtual desktop name above notes")
        checked: true
        enabled: !nameOnly.checked
    }

    Controls.Label {
        text: settings.resetText(qsTr("Virtual desktop names"),
            "虛擬桌面名稱", "虚拟桌面名称", "仮想デスクトップ名")
        font.bold: true
    }

    Controls.CheckBox {
        id: autoResetDesktopNames
        text: settings.resetText(qsTr("Automatically reset virtual desktop names at Plasma startup"),
            "在 Plasma 啟動時自動重設虛擬桌面名稱",
            "在 Plasma 启动时自动重置虚拟桌面名称",
            "Plasma 起動時に仮想デスクトップ名を自動的にリセット")
        checked: false
    }

    Controls.Label {
        Layout.fillWidth: true
        wrapMode: Text.WordWrap
        text: settings.resetText(
            qsTr("When enabled, reset all desktop names to Desktop 1, Desktop 2, and so on once at the start of the next login session. Changing this setting does not reset names immediately."),
            "啟用後，從下一次登入開始，每次登入時只重設一次桌面名稱為 Desktop 1、Desktop 2 等。變更此設定不會立即重設名稱。",
            "启用后，从下次登录开始，每次登录时仅重置一次桌面名称为 Desktop 1、Desktop 2 等。更改此设置不会立即重置名称。",
            "有効にすると、次回のログインセッション開始時に一度だけ、デスクトップ名を Desktop 1、Desktop 2 などにリセットします。この設定を変更しても、名前はすぐにはリセットされません。")
    }

    Controls.Button {
        icon.name: "edit-reset"
        text: settings.resetText(qsTr("Reset all virtual desktop names…"),
            "重設所有虛擬桌面名稱…", "重置所有虚拟桌面名称…", "すべての仮想デスクトップ名をリセット…")
        enabled: !settings.resetAllPending && (desktopInfo.desktopIds || []).length > 0
        onClicked: resetNamesConfirmation.open()
    }

    Controls.Label {
        Layout.fillWidth: true
        wrapMode: Text.WordWrap
        text: settings.resetText(qsTr("Restore names to Desktop 1, Desktop 2, and so on, and clear all icons. Notes and colors are kept."),
            "將名稱還原為 Desktop 1、Desktop 2 等，並清除所有圖示。保留筆記與配色。",
            "将名称还原为 Desktop 1、Desktop 2 等，并清除所有图标。保留笔记和配色。",
            "名前を Desktop 1、Desktop 2 などに戻し、すべてのアイコンを消去します。メモと配色は保持されます。")
    }

    Controls.Label {
        visible: settings.resetAllMessage.length > 0
        Layout.fillWidth: true
        wrapMode: Text.WordWrap
        color: settings.resetAllFailed ? PlasmaCore.Theme.negativeTextColor : palette.text
        text: settings.resetAllMessage
    }

    Controls.Dialog {
        id: resetNamesConfirmation
        parent: Controls.Overlay.overlay
        modal: true
        focus: true
        width: Math.min(460, Math.max(0, parent.width - 24))
        x: (parent.width - width) / 2
        y: Math.max(0, (parent.height - height) / 2)
        closePolicy: settings.resetAllPending ? Controls.Popup.NoAutoClose : Controls.Popup.CloseOnEscape
        title: settings.resetText(qsTr("Reset all virtual desktop names?"),
            "重設所有虛擬桌面名稱？", "重置所有虚拟桌面名称？", "すべての仮想デスクトップ名をリセットしますか？")
        onOpened: cancelResetButton.forceActiveFocus()

        contentItem: ColumnLayout {
            spacing: 12
            Controls.Label {
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                text: settings.resetText(
                    qsTr("Reset all existing virtual desktop names to Desktop 1, Desktop 2, and so on, and clear all icons? This takes effect immediately. Notes and colors will not change."),
                    "將所有虛擬桌面名稱還原為 Desktop 1、Desktop 2 等，並清除所有圖示？此操作立即生效，不影響筆記與配色。",
                    "将所有虚拟桌面名称还原为 Desktop 1、Desktop 2 等，并清除所有图标？此操作立即生效，不影响笔记和配色。",
                    "すべての仮想デスクトップ名を Desktop 1、Desktop 2 などに戻し、すべてのアイコンを消去しますか？すぐに反映され、メモと配色は変更されません。")
            }
            Controls.BusyIndicator {
                visible: settings.resetAllPending
                running: visible
                Layout.alignment: Qt.AlignHCenter
            }
            Controls.Label {
                visible: settings.resetAllPending
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                text: settings.resetText(qsTr("Resetting desktop names…"),
                    "正在重設桌面名稱…", "正在重置桌面名称…", "デスクトップ名をリセット中…")
            }
        }
        footer: Controls.DialogButtonBox {
            Controls.Button {
                id: cancelResetButton
                text: settings.resetText(qsTr("Cancel"), "取消", "取消", "キャンセル")
                enabled: !settings.resetAllPending
                Controls.DialogButtonBox.buttonRole: Controls.DialogButtonBox.RejectRole
            }
            Controls.Button {
                text: settings.resetText(qsTr("Reset All Names"), "重設所有名稱", "重置所有名称", "すべての名前をリセット")
                icon.name: "edit-reset"
                enabled: !settings.resetAllPending
                Controls.DialogButtonBox.buttonRole: Controls.DialogButtonBox.ActionRole
                onClicked: settings.resetAllDesktopNames()
            }
        }
    }

    Controls.Label {
        text: qsTr("Colors for virtual desktop")
        font.bold: true
    }

    Controls.ComboBox {
        id: desktopSelect
        Layout.fillWidth: true
        model: settings.desktopChoices
        textRole: "label"
        onActivated: settings.selectedDesktopKey = settings.desktopChoices[index].key
    }

    Controls.Label {
        Layout.fillWidth: true
        wrapMode: Text.WordWrap
        text: qsTr("Choose from 16 high-contrast Material 3-inspired color pairs. Each of desktops 1–16 gets a different automatic color; desktop 8 defaults to green. Customize foreground and background per desktop.")
    }

    Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: 54
        radius: 6
        color: settings.selectedBackgroundColor
        border.color: "#808080"
        border.width: 1

        Column {
            anchors.centerIn: parent
            spacing: 2
            Controls.Label {
                anchors.horizontalCenter: parent.horizontalCenter
                text: qsTr("Desktop %1 · %2").arg(settings.selectedDesktopNumber).arg(settings.selectedPreset.name)
                color: settings.selectedTitleColor
                font.bold: true
            }
            Controls.Label {
                anchors.horizontalCenter: parent.horizontalCenter
                text: qsTr("Preview of the note text")
                color: settings.selectedNoteColor
            }
        }
    }

    ColorPreference {
        title: qsTr("Foreground (desktop name and notes)")
        isBackground: false
        overrideValue: settings.selectedForegroundOverride
        fallbackColor: settings.selectedPreset.foreground
        onColorChosen: settings.setColor("foreground", value)
    }

    ColorPreference {
        title: qsTr("Background")
        isBackground: true
        overrideValue: settings.selectedBackgroundOverride
        fallbackColor: settings.selectedPreset.background
        onColorChosen: settings.setColor("background", value)
    }

    Controls.CheckBox {
        id: advancedTextColors
        text: qsTr("Advanced: customize name and note text separately")
        checked: false
    }

    ColumnLayout {
        visible: advancedTextColors.checked
        Layout.fillWidth: true
        ColorPreference {
            title: qsTr("Desktop name text (optional override)")
            isBackground: false
            overrideValue: settings.selectedTitleOverride
            fallbackColor: settings.selectedForegroundColor
            onColorChosen: settings.setColor("title", value)
        }
        ColorPreference {
            title: qsTr("Note text (optional override)")
            isBackground: false
            overrideValue: settings.selectedNoteOverride
            fallbackColor: settings.selectedForegroundColor
            onColorChosen: settings.setColor("note", value)
        }
    }

    Controls.Label {
        text: qsTr("Material 3 color pair presets")
        font.bold: true
    }

    GridLayout {
        Layout.fillWidth: true
        columns: 4
        rowSpacing: 6
        columnSpacing: 6

        Repeater {
            model: DesktopPalette.presets.length
            delegate: Controls.Button {
                Layout.fillWidth: true
                Layout.minimumWidth: 86
                Layout.preferredHeight: 38
                background: Rectangle {
                    radius: 5
                    color: DesktopPalette.forIndex(index).background
                    border.width: 1
                    border.color: "#808080"
                }
                contentItem: Controls.Label {
                    text: String(index + 1) + " · " + DesktopPalette.forIndex(index).name
                    color: DesktopPalette.forIndex(index).foreground
                    font.bold: true
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                }
                onClicked: settings.applyPreset(index)
            }
        }
    }

    Controls.Button {
        text: qsTr("Restore this desktop's automatic colors")
        onClicked: settings.resetSelectedColors()
    }

    Controls.Label {
        Layout.fillWidth: true
        wrapMode: Text.WordWrap
        text: qsTr("Click Apply to save color choices across restarts. Restoring removes this desktop's overrides and returns to its assigned preset. Notes remain session-only and are cleared on Plasma restart.")
    }
}
