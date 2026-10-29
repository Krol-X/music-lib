import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import Quickshell.Services.Mpris
import qs.Ui
import qs.Commons
import qs.Commons as Commons

BarWidget {
  id: root
  moduleName: "omarchy.media"

  readonly property var mediaService: bar?.shell?.firstPartyServiceFor("omarchy.media")
  readonly property var activePlayer: mediaService ? mediaService.activePlayer : null
  readonly property var sourcePlayers: mediaService ? mediaService.sourcePlayers : []

  readonly property bool hasMedia: activePlayer !== null && (activePlayer.trackTitle || activePlayer.trackArtist)
  readonly property string playIcon: activePlayer && activePlayer.isPlaying ? "󰏤" : "󰐊"
  readonly property string title: activePlayer ? (activePlayer.trackTitle || "") : ""
  readonly property string artist: activePlayer ? (activePlayer.trackArtist || "") : ""

  property bool popupOpen: false
  // filter/реквизиты редактирования в фокусе — клавиатура принадлежит полям.
  readonly property bool mediaEditing: filterField.activeFocus || editTitle.activeFocus
    || editArtist.activeFocus || editAlbum.activeFocus || editGenre.activeFocus
  // Пустая библиотека у НАШЕГО плеера: транспорт и заголовок трека глушим —
  // мост честно рапортует последний удалённый трек, верить ему уже нельзя.
  readonly property bool emptyLib: isOurPlayer && library.length === 0

  function close() { popupOpen = false }
  property real maxLabelWidth: 180

  // ── плейлист библиотеки ────────────────────────────────────────────────────
  //
  // Источник справа — HTTP сервер, тот же, что у MPRIS-моста (о нём сверяется
  // все идентификаторы треков и очередь). Адрес переопределяется как у моста.
  readonly property string server: Quickshell.env("MUSICLIB_SERVER") || "http://127.0.0.1:3000"
  // Секция плейлиста имеет смысл только когда активен наш мост.
  readonly property bool isOurPlayer: activePlayer
    ? String(activePlayer.dbusName || "").indexOf("musiclib") !== -1
    : false

  property var library: []
  property bool libraryLoading: false

  // Длина текущего трека в секундах (MPRIS length; Quickshell отдаёт их
  // уже в секундах). Ноль — перемотка не показываем вовсе.
  readonly property real trackLength: activePlayer ? (activePlayer.length ?? 0) : 0

  // Сортировка плейлиста — локальная, по уже скачанному списку. Четыре
  // режима и направление; дефолты честные: «Recent» и «Newest» смотрим
  // сверху вниз по времени (desc), текстовые поля — по алфавиту (asc).
  property int sortIndex: 0 // 0 Title, 1 Recent, 2 Newest
  readonly property var sortLabels: ["Title", "Recent", "Newest"]
  readonly property string sortLabel: sortLabels[sortIndex]
  property bool orderDesc: false
  readonly property var sortDefaultDesc: [false, true, true]
  // «Селект» режима: меню выбора рисуется на месте плейлиста.
  property bool sortMenuOpen: false

  // Вид решает и порядок очереди моста: на любую смену — сообщение в мост.
  onSortIndexChanged: notifyQueueSort()
  onOrderDescChanged: notifyQueueSort()

  function pickSort(i) {
    sortIndex = i
    orderDesc = sortDefaultDesc[i]
    sortMenuOpen = false
    uploadPanelOpen = false
  }

  function mmss(sec) {
    const s = Math.max(0, Math.floor(sec || 0))
    return Math.floor(s / 60) + ":" + (s % 60 < 10 ? "0" : "") + (s % 60)
  }

  // Плейлист, каким его видит попап: фильтр по подстроке (название,
  // исполнитель, альбом) плюс сортировка в выбранном режиме и направлении.
  // Порядок очереди моста от этого независим — он всегда album/asc с
  // сервера; здесь только взгляд глазами. Направление — переворот
  // компаратора.
  readonly property var playlist: {
    const q = filterField.text.trim().toLowerCase()
    let items = root.library
    if (q !== "") {
      items = items.filter(function(t) {
        return [t.title, t.artist, t.album, t.filename].some(function(s) {
          return s && s.toLowerCase().indexOf(q) !== -1
        })
      })
    }
    items = items.slice()
    // Режим «Recent» показывает только то, что играло: непрослушанные
    // треки (lastPlayed null) убраны из вида совсем.
    if (root.sortIndex === 1) {
      items = items.filter(function(t) { return !!t.lastPlayed })
    }
    const num = function(x) { return x === null || x === undefined ? 0 : Number(x) }
    const flip = function(c) { return root.orderDesc ? -c : c }
    // Безопасное сравнение nullable-текста: пустые/null значения ВСЕГДА уезжают в конец,
    // как и в SQL-выборке сервера (IS NULL на первом месте)
    const cmpText = function(a, b) {
      const aEmpty = !a || String(a).trim() === ""
      const bEmpty = !b || String(b).trim() === ""
      if (aEmpty && bEmpty) return 0
      if (aEmpty) return 1
      if (bEmpty) return -1
      return flip(String(a).localeCompare(String(b)))
    }
    // Последний ключ ВСЕГДА id: у библиотеки полно треков с одинаковыми
    // тегами (разные рипы, Part 1/Part 2 с одинаковым заголовком), и без
    // явного tie-break их взаимный порядок — случайность Array.sort. Раньше
    // из-за этого Next «прыгал» между ними. id уникален и не переворачивается:
    // направление сортировки про пользователя, порядок внутри группы по названию.
    const cmpId = function(a, b) {
      if (!a || !b || a.id === b.id) return 0
      return String(a.id) < String(b.id) ? -1 : 1
    }

    if (root.sortIndex === 0) {
      // 0: Title — по названию (или имени файла), затем по исполнителю,
      // альбому и номеру трека. Все текстовые ключи через cmpText, а не голый
      // localeCompare: только так работает переворот направления (desc) и
      // одинаковая обработка пустых значений. Компаратор обязан совпадать с
      // orderTracks в мосте, иначе Next уйдёт не по нарисованному списку.
      items.sort(function(a, b) {
        return cmpText(a.title || a.filename, b.title || b.filename)
          || cmpText(a.artist, b.artist)
          || cmpText(a.album, b.album)
          || num(a.trackNo) - num(b.trackNo)
          || cmpId(a, b)
      })
    } else if (root.sortIndex === 1) {
      // 1: Recent — по штампу последнего прослушивания (те же ключи, что в мосте)
      items.sort(function(a, b) {
        return flip(String(a.lastPlayed).localeCompare(String(b.lastPlayed)))
          || cmpText(a.title || a.filename, b.title || b.filename)
          || cmpId(a, b)
      })
    } else {
      // 2: Newest — по дате добавления. Дату показываем рядом с треком:
      // в этом режиме она и есть смысл порядка, по названию строки её не вывести.
      items.sort(function(a, b) {
        return cmpText(a.createdAt, b.createdAt)
          || cmpText(a.title || a.filename, b.title || b.filename)
          || cmpId(a, b)
      })
    }
    return items
  }

  // id играющего трека приходит ОТ МОСТА через sort-сокет ("now <id>"):
  // mpris:trackid мост отдаёт, но Quickshell не пробрасывает это свойство
  // в QML, а mpris:artUrl есть не у каждого трека (нет обложки — нет artUrl).
  // Поэтому единственный надёжный источник id — push от самого моста.
  property string bridgeTrackId: ""

  // Индекс единственной подсвечиваемой строки: точный матч по id от моста.
  // Фоллбэк по тегам — только если id ещё не пришёл (или пришёл от чужого
  // плеера) И в списке ровно одно совпадение: при дублях названий подсветка
  // «первой попавшейся» и есть тот самый баг, ради которого всё затевалось.
  readonly property int currentPlaylistRow: {
    if (!root.activePlayer) return -1
    const lib = root.playlist
    const id = root.bridgeTrackId
    if (id !== "") {
      for (let i = 0; i < lib.length; i++)
        if (lib[i].id === id) return i
      // id известен, но в списке его нет (фильтр/сортировка/пока не подгрузили):
      // подсвечивать нечего — фоллбэк по тегам тут соврал бы.
      return -1
    }
    const t = root.activePlayer.trackTitle ?? ""
    const a = root.activePlayer.trackArtist ?? ""
    let found = -1
    for (let i = 0; i < lib.length; i++) {
      const it = lib[i]
      if ((it.title ?? "") === t && (it.artist ?? "") === a) {
        if (found !== -1) return -1   // два совпадения — не выбираем ни одно
        found = i
      }
    }
    return found
  }

  // Мягко показать то, что играется: при открытии попапа прокрутить список
  // к текущей строке, чтобы она была не где-то за экраном.
  property bool scrollPending: false

  // Показать играющий трек. Ключевое: список НЕ центрируется при каждой смене
  // трека — он дёргался так раз за переход. Правило: если строка целиком в
  // окне, не трогаем список вообще; если вышла — ставим её в середину.
  function scrollToCurrent() {
    const list = root.playlist
    // Та же строка, что подсвечена: по id от моста, иначе — по currentPlaylistRow
    // (уникальное совпадение по тегам). Отдельный поиск «первого по тегам» здесь
    // прокручивал бы не к тому треку при дублях названий.
    const idx = root.currentPlaylistRow
    if (idx < 0 || idx >= list.length) return

    // Геометрия строки считается арифметикой: все строки одного роста плюс
    // отступ в колонке. Список — Flickable, поэтому contentY двигаем руками.
    const rowH = Style.space(38) + Style.space(1)
    const rowTop = idx * rowH
    const rowBottom = rowTop + Style.space(38)
    const viewTop = trackFlick.contentY
    const viewBottom = viewTop + trackFlick.height

    // Строка в окне целиком — самое частое дело при переходах Next/Prev,
    // и именно этот случай обязан быть тихим.
    if (rowTop >= viewTop && rowBottom <= viewBottom) return

    // Вышла за окно — ставим в середину, а не «впритык к краю». Прижим к краю
    // хуже: следующий соседний трек тут же снова оказывается за границей, и
    // список ползёт за каждым треком (проверено: 11 сдвигов на 11 переходов
    // против 3 с центрированием). В середине окна остаётся запас соседей
    // сверху и снизу, поэтому переходы внутри экрана список не трогают.
    const center = rowTop - Math.floor((trackFlick.height - Style.space(38)) / 2)
    const maxY = Math.max(0, trackFlick.contentHeight - trackFlick.height)
    trackFlick.contentY = Math.max(0, Math.min(center, maxY))
  }

  // ── CRUD библиотеки из попапа ─────────────────────────────────────────────
  //
  // Заливка (curl-процесс по цепочке путей из zenity), правка метаданных
  // (PATCH) и удаление (DELETE в два подтверждения). Правка заменяет поиск
  // и список в попапе на форму; роль моста — только очередь, ей CRUD не мешает.
  property var editingTrack: null // копия записи из library
  property bool confirmDelete: false
  property string editStatus: ""
  property bool editError: false

  property bool uploadBusy: false
  // Очередь: {path, name, state: pending|uploading|ok|fail, pct, resp}.
  // Проценты теперь РАСТУТ внутри воркеров (uploading-фаза), а фаза c NN%
  // (конвертация сервером) идёт через push в convertMap: тики не трогают
  // массив — Repeater строки не пересобирает.
  property var uploadItems: []
  // Имя файла → % конвертации на сервере (event "convert").
  property var convertMap: ({})
  property int uploadOk: 0
  property int uploadFail: 0
  // Параллелизм 3: пока конвертируется один, следующий заливается.
  property int uploadParallel: 3
  // Первая ошибка заливки попадает в итог — иначе она тонет за статусом.
  property string uploadLastError: ""
  // Панель прогресса на месте списка треков; открывается на время заливки.
  property bool uploadPanelOpen: false
  property bool uploadCancelled: false
  // Сводный прогресс очереди: готовые файлы + доли бегущих. Отдельная
  // полоска + счётчик в шапке панели; общий статус в попапе не трогаем.
  // Читаем проценты из СВОЙСТВ воркеров: тик p:NN% не трогает uploadItems,
  // Repeater не пересобирает строки (иначе прокрутка умирает).
  readonly property real uploadFrac: {
    const total = Math.max(1, uploadItems.length)
    var done = uploadOk + uploadFail
    for (let w = 0; w < uploadWorkers.length; w++) {
      const wk = uploadWorkers[w]
      if (wk.running && wk.itemId >= 0) done += wk.pct / 100
    }
    return Math.min(1, done / total)
  }
  readonly property string uploadSummary: {
    const n = uploadItems.length
    const k = uploadOk + uploadFail
    const pct = Math.round(uploadFrac * 100)
    if (n === 0 && !uploadBusy) return "no uploads yet"
    if (uploadBusy) return "uploading — " + k + "/" + n + " (" + pct + "%)"
    const base = uploadFail > 0
      ? k + " ok, " + uploadFail + " failed"
      : "done: " + uploadOk + " track" + (uploadOk > 1 ? "s" : "")
    return base + (uploadLastError !== "" ? " — " + uploadLastError : "")
  }
  // Путь к uploader.py рядом с этим файлом QML.
  readonly property string uploaderPath: localPath(Qt.resolvedUrl("uploader.py"))

  function localPath(url) {
    const s = url.toString()
    return s.startsWith("file://") ? s.slice("file://".length) : s
  }

  Process {
    id: pickProc
    // Что сейчас делает процесс: 0 — диалог файлов, 1 — диалог папки,
    // 2 — рекурсивный find по выбранной папке. onStreamFinished смотрит
    // на него, потому что один Process живёт все три шага.
    property int mode: 0
    stdout: StdioCollector {
      onStreamFinished: root.pickFinished(pickProc.mode, text)
    }
  }

  // Разовая диагностика первого запуска: если python-аплоадер не стартует,
  // журнал подскажет и путь, и причину.
  Component.onCompleted: {
    loadLibrary()
    console.warn("media: uploader path =", root.uploaderPath)
  }

  function uploadPick() {
    // Диалог против grab'а попапа: пока попап держит клавиатуру, zenity
    // уходит под виджет. Закрываю себя; после выбора файлов открываю
    // обратно сразу — панель прогресса теперь сама по себе живёт тут.
    if (popupOpen) popupOpen = false
    pickProc.mode = 0
    pickProc.command = ["zenity", "--file-selection", "--multiple",
      // zenity по умолчанию склеивает пути через "|" — а имя файла может
      // содержать такой символ, да и split по "\n" ниже честнее.
      "--separator", "\n",
      "--title", "Upload to library",
      "--file-filter", "Audio | *.mp3 *.flac *.wav *.ogg *.mka *.opus *.aac *.wma *.aiff *.m4a",
      "--file-filter", "All files | *"]
    pickProc.running = true
  }

  function uploadPickFolder() {
    if (popupOpen) popupOpen = false
    pickProc.mode = 1
    pickProc.command = ["zenity", "--file-selection", "--directory",
      "--title", "Upload folder to library"]
    pickProc.running = true
  }

  function pickFinished(mode, text) {
    if (mode === 0) {
      uploadPicked(text)
      return
    }
    if (mode === 1) {
      // Папка выбрана — гоним find прямо в этой панели (mode 2):
      // фильтр по аудио-расширениям, рекурсия на любую глубину, sort —
      // порядок в очереди заливки предсказуем.
      const dir = String(text).trim()
      if (dir === "") {
        popupOpen = true
        return
      }
      pickProc.mode = 2
      pickProc.command = ["bash", "-c",
        // Цитирование папке не нужно: find получает её как $@ под выкачкой
        // bash -c "script" stub args… — скобки и пробелы в путях живы.
        'find "$@" -type f 2>/dev/null'
        + " | grep -iE '\\.(mp3|flac|wav|ogg|mka|opus|aac|wma|aiff|m4a)$'"
        + " | sort",
        "find", dir]
      pickProc.running = true
      return
    }
    // mode 2: find отработал.
    if (String(text).trim() === "") {
      editError = true
      editStatus = "no audio files found"
      popupOpen = true
      return
    }
    uploadPicked(text)
  }

  function uploadPicked(text) {
    const paths = String(text).trim().split("\n").filter(Boolean)
    if (paths.length === 0) {
      // Отмена диалога: вернуть попап.
      popupOpen = true
      return
    }
    uploadOk = 0
    uploadFail = 0
    uploadCancelled = false
    uploadLastError = ""
    uploadBusy = true
    convertMap = ({})
    uploadItems = paths.map(function(p) {
      const base = p.slice(p.lastIndexOf("/") + 1)
      return { path: p, name: base === "" ? p : base, state: "pending", pct: 0 }
    })
    uploadPanelOpen = true
    // Попап возвращаем сразу — панель прогресса живёт там.
    popupOpen = true
    pumpUpload()
  }

  // Воркер заливки: один Process + его строка очереди. Проценты и ответ
  // сервера живут в СВОЙСТВАХ воркера: тик p:NN% переписывает число, а не
  // массив очереди — Repeater строки не пересобирает, GUI не дёргается.
  component UploadWorker: Process {
    // Строка очереди, за которую воркер жив; -1 — свободен/закончил.
    property int workerId: 0
    property int itemId: -1
    property real pct: 0      // последний p:NN% этого воркера
    property string resp: ""  // финальная строка {} от сервера
    stdout: SplitParser {
      splitMarker: "\n"
      onRead: function(data) { root.uploadLine(workerId, data) }
    }
    stderr: StdioCollector {
      onStreamFinished: if (text !== "") console.warn("media: uploader stderr:", text)
    }
    onRunningChanged: if (!running && itemId >= 0) root.uploadFinished(workerId)
  }

  UploadWorker { id: uploadWorkerA; workerId: 0 }
  UploadWorker { id: uploadWorkerB; workerId: 1 }
  UploadWorker { id: uploadWorkerC; workerId: 2 }
  readonly property var uploadWorkers: [uploadWorkerA, uploadWorkerB, uploadWorkerC]

  function markItem(i, state) {
    const items = uploadItems.slice()
    items[i] = Object.assign({}, items[i], { state: state })
    uploadItems = items
  }

  function uploadLine(wid, data) {
    const line = String(data).trim()
    if (line === "") return
    const wk = uploadWorkers[wid]
    if (line.startsWith("{")) {
      wk.resp = line
      return
    }
    const m = line.match(/^p:(\d+)%$/)
    if (m) {
      wk.pct = Number(m[1])
      // Разовая диагностическая точка: доехал ли до UI финальный тик.
      if (wk.pct === 100) console.warn("media: p:100 wid =", wid)
    }
  }

  function pumpUpload() {
    var active = false
    for (let w = 0; w < uploadWorkers.length; w++) {
      const wk = uploadWorkers[w]
      if (wk.running) { active = true; continue }
      const idx = uploadItems.findIndex(function(it) { return it.state === "pending" })
      if (idx === -1) break
      const items = uploadItems.slice()
      items[idx] = Object.assign({}, items[idx], { state: "uploading", pct: 0, resp: "" })
      uploadItems = items
      console.warn("media: uploader run:", root.uploaderPath, "|", uploadItems[idx].path)
      wk.itemId = idx
      wk.pct = 0
      wk.resp = ""
      wk.command = ["python3", root.uploaderPath, uploadItems[idx].path, root.server]
      wk.running = true
      active = true
    }
    if (active) uploadFollow()
    if (!active) {
      uploadBusy = false
      loadLibrary()
      // Панель остаётся открытой — пользователь пробежит глазами ✓/✕
      // и закроет сам (кнопка переключается в "done").
    }
  }

  function uploadFinished(wid) {
    const wk = uploadWorkers[wid]
    const idx = wk.itemId
    wk.itemId = -1
    // Отмена или конец пачки: сработавшие после kill воркеры — перезапуск
    // очереди здесь был бы воскрешением отменённой заливки.
    if (!uploadBusy) return
    const doneName = uploadItems[idx].name
    let ok = false
    let msg = "server did not respond"
    try {
      const r = JSON.parse(wk.resp)
      if (r && (r.success || r.existed)) { ok = true; uploadOk++ }
      else msg = r.error || "server refused"
    } catch (e) {
      msg = "bad server response: " + String(wk.resp).slice(0, 60)
    }
    wk.resp = ""
    markItem(idx, ok ? "ok" : "fail")
    purgeConvert(doneName)
    if (!ok) { uploadFail++; uploadLastError = msg; editStatus = msg; editError = true }
    pumpUpload()
  }

  // Строка кончила жить — вычистить её конвертацию из карты.
  function purgeConvert(name) {
    if (!(name in root.convertMap)) return
    const m = Object.assign({}, root.convertMap)
    delete m[name]
    root.convertMap = m
  }

  // Автопрокрутка панели заливки: следим за последним бегущим «→», чтобы
  // конвейер из трёх воркеров всегда был в кадре длинной пачки.
  readonly property real uploadRowPitch: Style.space(26) + Style.space(1)

  function uploadFollow() {
    if (!uploadBusy) return
    var last = -1
    for (let i = 0; i < uploadItems.length; i++)
      if (uploadItems[i].state === "uploading") last = i
    if (last === -1) return
    const y = (last + 1) * uploadRowPitch - uploadRowsFlick.height + Style.space(4)
    uploadRowsFlick.contentY = Math.max(0,
      Math.min(uploadRowsFlick.contentHeight - uploadRowsFlick.height, y))
  }

  function uploadCancel() {
    if (!uploadBusy) return
    uploadCancelled = true
    uploadBusy = false
    // Убить всех бегущих: Process.running=false у Quickshell — SIGTERM.
    // Их строки честно помечаем fail("cancelled"), чтобы панель не несла
    // мёртвые «стрелки».
    for (let w = 0; w < uploadWorkers.length; w++) {
      const wk = uploadWorkers[w]
      if (wk.running) {
        if (wk.itemId >= 0) markItem(wk.itemId, "fail")
        wk.itemId = -1
        wk.resp = ""
        wk.pct = 0
        wk.running = false
      }
    }
    // pending остаются в панели — пользователь решает (clear all уберёт).
    uploadLastError = "cancelled"
    editStatus = "upload cancelled"
  }

  // Чистка панели: null — вычистить всё, массив state — только эти строки.
  function clearUploadRows(states) {
    const kept = states === null
      ? []
      : uploadItems.filter(function(it) { return !states.includes(it.state) })
    uploadItems = kept
    if (kept.length === 0) uploadPanelOpen = false
  }

  // Одна строка — кнопка «✕» справа от строки (ok/fail после заливки).
  function removeUploadRow(i) {
    const kept = uploadItems.slice()
    kept.splice(i, 1)
    uploadItems = kept
    if (kept.length === 0) uploadPanelOpen = false
  }

  function patchTrack(id, payload) {
    editStatus = "saving…"
    editError = false
    const xhr = new XMLHttpRequest()
    xhr.open("PATCH", root.server + "/tracks/" + id)
    xhr.setRequestHeader("Content-Type", "application/json")
    xhr.onreadystatechange = function() {
      if (xhr.readyState !== 4) return
      if (xhr.status === 200) {
        editingTrack = null
        editStatus = ""
        loadLibrary()
      } else {
        editError = true
        try { editStatus = JSON.parse(xhr.responseText).error || ("error " + xhr.status) }
        catch (e) { editStatus = "error " + xhr.status }
      }
    }
    xhr.send(JSON.stringify(payload))
  }

  function saveEdit() {
    const t = editingTrack
    if (!t) return
    // Минимальное требование к треку — имя: сохранять без него запрещаю.
    if (editTitle.text.trim() === "") {
      editError = true
      editStatus = "name required"
      return
    }
    patchTrack(t.id, {
      title: editTitle.text,
      artist: editArtist.text,
      album: editAlbum.text,
      genre: editGenre.text,
    })
  }

  function deleteTrack() {
    const t = editingTrack
    if (!t) return
    // Подтверждение выражено самой кнопкой ("delete" → accent "really delete?").
    if (!confirmDelete) {
      confirmDelete = true
      return
    }
    confirmDelete = false
    editError = false
    editStatus = "deleting…"
    const xhr = new XMLHttpRequest()
    xhr.open("DELETE", root.server + "/tracks/" + t.id)
    xhr.onreadystatechange = function() {
      if (xhr.readyState !== 4) return
      if (xhr.status === 200 || xhr.status === 404) {
        editingTrack = null
        editStatus = ""
        loadLibrary()
      } else {
        editError = true
        try { editStatus = JSON.parse(xhr.responseText).error || ("error " + xhr.status) }
        catch (e) { editStatus = "error " + xhr.status }
      }
    }
    xhr.send()
  }

  function openEditor(track) {
    editingTrack = Object.assign({}, track) // копия: не мутируем библиотечную
    confirmDelete = false
    editStatus = ""
    editError = false
  }

  function loadLibrary() {
    if (libraryLoading) return
    libraryLoading = true
    const xhr = new XMLHttpRequest()
    // sort=title — та же база, что берёт мост (QUEUE_PARAMS). Раньше здесь стоял
    // sort=album, и это был корень «Next уходит не туда»: сервер отдавал два
    // разных порядка, а мост поверх своего ещё раз сортировал в JS — списки
    // расходились по знакам препинания, и позиция играющего не совпадала с
    // позицией нарисованной строки.
    xhr.open("GET", `${server}/tracks?limit=200&sort=title&order=asc`)
    xhr.onreadystatechange = function() {
      if (xhr.readyState !== 4) return
      libraryLoading = false
      if (xhr.status !== 200) return
      try {
        library = JSON.parse(xhr.responseText).items ?? []
      } catch (e) {
        console.warn("плейлист: не разобрал JSON от сервера:", e)
      }
    }
    xhr.send()
  }

  onPopupOpenChanged: if (popupOpen) {
    loadLibrary()
    scrollPending = true
    openScrollTimer.restart()
    // Поле поиска сразу в фокусе: попап открыт клавиатурно-занятым grab'ом,
    // первый клик по нему иногда теряется — не заставляю жалиться дважды.
    if (filterField) filterField.forceActiveFocus()
    // Мост мог перезалиться, пока попап был закрыт — напомним свой вид
    // и уточним, что играет: за время закрытия попапа он мог смениться.
    notifyQueueSort()
    requestNow()
  } else {
    // Возвращение к списку — не оставить висеть открытое меню сортировки.
    sortMenuOpen = false
  }
  onLibraryChanged: if (scrollPending) { scrollPending = false; openScrollTimer.restart() }

  // Когда сменился текущий трек при открытом попапе — подтянуть список к нему.
  // Ключ ведём по id от моста: у дублей с одинаковыми тегами title+artist не
  // меняется при переходе, и автоскролл бы молчал.
  readonly property string currentTrackKey: bridgeTrackId !== ""
    ? bridgeTrackId
    : (activePlayer
      ? ((activePlayer.trackTitle || "") + "|" + (activePlayer.trackArtist || ""))
      : "")
  onCurrentTrackKeyChanged: if (popupOpen) openScrollTimer.restart()
  Timer {
    id: openScrollTimer
    interval: 120
    repeat: false
    onTriggered: root.scrollToCurrent()
  }

  // Push-канал «played»: сервер слушает unix-сокет в XDG_RUNTIME_DIR и шлёт
  // строку JSON за \n на каждый штамп прослушивания. «Недавно прослушанные»
  // поднимает трек по-живому, не дожидаясь (пере)открытия попапа.
  Socket {
    id: pushSock
    path: Quickshell.env("XDG_RUNTIME_DIR") + "/music-lib-push.sock"
    parser: SplitParser {
      splitMarker: "\n"
      onRead: function(data) {
        console.log("плейлист: пуш прилетел:", String(data).slice(0, 60))
        try {
          const ev = JSON.parse(String(data))
          if (ev && ev.event === "convert") {
            // Прогресс конвертации: карта имя → %, отдельная от uploadItems —
            // тики не пересобирают массив и строки Repeater'а.
            const name = String(ev.name ?? "")
            if (name === "") return
            let alive = false
            for (let i = 0; i < root.uploadItems.length; i++) {
              const it = root.uploadItems[i]
              if (it.name === name && it.state !== "ok" && it.state !== "fail") { alive = true; break }
            }
            if (!alive) return
            const m = Object.assign({}, root.convertMap)
            m[name] = Number(ev.pct ?? 0)
            root.convertMap = m
            return
          }
          if (ev && ev.event === "played") {
            if (!root.popupOpen || root.sortIndex !== 1 || root.sortMenuOpen) return
            console.log("плейлист: пуш 'played' получен")
            root.loadLibrary()
          }
        } catch (e) {
          // Мусорная строка не должна ронять подписку — игнорим.
          console.warn("плейлист: пуш не разобран:", e)
        }
      }
    }
    // Клиент коннектится сам при рождении; рестарт сервера закрывает
    // соединение и трогает reconnectTimer через onConnectedChanged.
    Component.onCompleted: connected = true
  }

  // Канал «какой вид сортировки выбран» → мост: строка "mode [asc|desc]".
  // Мост пересортирует очередь теми же ключами, что и список — next идёт
  // по видимому порядку. Reconnect как у push: мост мог перезапуститься.
  //
  // Сокет двусторонний: мост шлёт обратно "now <id>" при каждой смене трека.
  // Это единственный способ узнать id играющего — у MprisPlayer в Quickshell
  // нет trackId, а artUrl есть не у всех треков.
  Socket {
    id: sortSock
    path: Quickshell.env("XDG_RUNTIME_DIR") + "/music-lib-sort.sock"
    parser: SplitParser {
      splitMarker: "\n"
      onRead: function(data) {
        const line = String(data).trim()
        if (line.startsWith("now ")) {
          const id = line.slice(4).trim()
          root.bridgeTrackId = /^[0-9a-f]{64}$/.test(id) ? id : ""
          console.warn("media: now=", root.bridgeTrackId.slice(0, 8), "row=", root.currentPlaylistRow, "len=", root.playlist.length)
          return
        }
        // Мусор в обратном канале игнорируем: наш sort-режим туда не пишется.
      }
    }
    // connected=true — асинхронная операция, поэтому спросить «now» надо именно
    // здесь, в Connected: в Component.onCompleted сокет ещё не поднят, и запрос
    // ушёл бы в никуда. announceNow приходит только при СМЕНЕ трека, так что
    // без этого запроса виджет, поднятый при уже играющем треке, id не узнает.
    onConnectedChanged: {
      if (connected) {
        notifyQueueSort()
        requestNow()
      } else {
        sortReconnect.restart()
      }
    }
    Component.onCompleted: connected = true
  }

  Timer {
    id: sortReconnect
    interval: 5000
    onTriggered: sortSock.connected = true
  }

  function requestNow() {
    if (!sortSock || !sortSock.connected) { sortReconnect.restart(); return }
    try { sortSock.write("now\n") } catch (e) {
      console.warn("media: не удалось спросить now:", e)
    }
  }

  function notifyQueueSort() {
    if (!sortSock || !sortSock.connected) { sortReconnect.restart(); return }
    // Порядок здесь обязан совпадать с sortLabels и с индексами sortIndex
    // (0 Title, 1 Recent, 2 Newest), а также с QUEUE_SORT_MODES в мосте.
    // Держать это в трёх местах — источник рассинхрона, поэтому менять
    // приходится сразу во всех; лишний элемент здесь тихо шёл бы мосту
    // не тем режимом, что нарисован на экране.
    const names = ["title", "recent", "newest"]
    // Фоллбэк — title, а не album: режима album больше нет ни здесь, ни в
    // мосте (QUEUE_SORT_MODES), и такой запрос он бы просто проигнорировал.
    const mode = names[root.sortIndex] ?? "title"
    try {
      sortSock.write(mode + (root.orderDesc ? " desc" : " asc") + "\n")
    } catch (e) {
      console.warn("media: sort-канал не отвечает:", e)
    }
  }

  // Контрольный поллинг: сокет может чихнуть (рестарт сервера), редкий
  // запрос раз в 15 секунд ничего не стоит — страховкой от пропущенных
  // событий при живом попапе.
  Timer {
    id: recentPollTimer
    interval: 15000
    repeat: true
    running: root.popupOpen && root.isOurPlayer && root.sortIndex === 1 && !root.sortMenuOpen
    onTriggered: root.loadLibrary()
  }
  // Реконнект push-сокета: сервер мог рестартнуться (или файл-сокет
  // пересоздавался чьим-то упавшим биндом) — пробуем каждые 5 секунд,
  // пока сокет разъединён: пропущенная попытка не хоронит канал навсегда.
  Timer {
    id: reconnectTimer
    interval: 5000
    repeat: true
    running: pushSock !== null && !pushSock.connected
    onTriggered: pushSock.connected = true
  }

  // Quickshell не перетикает position сам: по докам заставляем его сигнал
  // руками, пока играет и попап открыт (иначе слайдер и время замирают
  // до следующего скачка позиции).
  Timer {
    interval: 500
    repeat: true
    running: root.popupOpen && root.activePlayer !== null && root.activePlayer.isPlaying && root.activePlayer.canSeek
    onTriggered: if (root.activePlayer) root.activePlayer.positionChanged()
  }

  visible: hasMedia
  implicitWidth: hasMedia ? row.implicitWidth + Style.space(14) : 0
  implicitHeight: barSize

  Row {
    id: row
    anchors.centerIn: parent
    spacing: Style.space(6)

    Text {
      id: glyph
      textFormat: Text.PlainText
      anchors.verticalCenter: parent.verticalCenter
      text: root.playIcon
      color: activePlayer && activePlayer.isPlaying ? root.bar.barForeground : Qt.darker(root.bar.barForeground, 1.5)
      font.family: root.bar.fontFamily
      font.pixelSize: Style.font.body
      Behavior on color {
        enabled: !root.bar || root.bar.foregroundAnimationEnabled
        ColorAnimation { duration: Style.duration(160) }
      }
    }

    Item {
      id: scrollClip
      width: Math.min(root.maxLabelWidth, labelText.implicitWidth)
      height: glyph.height
      clip: true
      anchors.verticalCenter: parent.verticalCenter
      visible: !root.bar.vertical && root.title !== "" && !root.emptyLib

      Text {
        id: labelText
        textFormat: Text.PlainText
        text: root.title + (root.artist ? "  ·  " + root.artist : "")
        color: root.bar.barForeground
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.body
        anchors.verticalCenter: parent.verticalCenter

        property bool needsScroll: implicitWidth > scrollClip.width

        NumberAnimation on x {
          id: scrollAnim
          running: labelText.needsScroll && !root.popupOpen && !root.bar.vertical && !Style.reduceMotion
          // Stopped for reduced motion, the title reads from its start again.
          onRunningChanged: if (!running && Style.reduceMotion) labelText.x = 0
          loops: Animation.Infinite
          duration: Math.max(6000, labelText.implicitWidth * 25)
          from: scrollClip.width
          to: -labelText.implicitWidth
          easing.type: Easing.Linear
        }
      }
    }

    // Пустая библиотека: глиф плюс короткая подпись вместо мёртвого титула —
    // строка щедрее на ширину и честно говорит, что играть нечего.
    Text {
      textFormat: Text.PlainText
      anchors.verticalCenter: parent.verticalCenter
      visible: root.emptyLib
      text: "library is empty"
      color: Qt.darker(root.bar.barForeground, 1.5)
      font.family: root.bar.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
  }

  MouseArea {
    anchors.fill: parent
    hoverEnabled: true
    cursorShape: root.activePlayer ? Qt.PointingHandCursor : Qt.ArrowCursor
    acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton

    onClicked: function(mouse) {
      if (!root.activePlayer) return
      if (mouse.button === Qt.MiddleButton) {
        if (root.mediaService) root.mediaService.runAction("next", false)
      } else if (mouse.button === Qt.RightButton) {
        root.popupOpen = !root.popupOpen
      } else if (root.emptyLib) {
        // Играть нечего: ЛКМ открывает попап (там же заливка «＋»),
        // а не дёргает playPause по мёртвым метаданным.
        root.popupOpen = !root.popupOpen
      } else {
        if (root.mediaService) root.mediaService.runAction("playPause", false)
      }
    }
    onWheel: function(wheel) {
      if (!root.activePlayer) return
      if (wheel.angleDelta.y > 0 && root.mediaService) root.mediaService.runAction("previous", false)
      else if (wheel.angleDelta.y < 0 && root.mediaService) root.mediaService.runAction("next", false)
    }
    onEntered: if (root.bar) root.bar.showTooltip(root, root.hasMedia ? (root.title + (root.artist ? " — " + root.artist : "")) : "")
    onExited: if (root.bar) root.bar.hideTooltip(root)
  }

  // KeyboardPanel вместо PopupCard: xdg-popup получает клавиатуру только
  // после клика через родительскую поверхность, из-за чего поля лечились
  // хаками (TapHandler + forceActiveFocus). KeyboardPanel праймует
  // клавиатуру через layer-shell (Exclusive → OnDemand).
  KeyboardPanel {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    focusTarget: editPanel
    contentWidth: popup.fittedContentWidth(Style.space(320))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    // Пока фокус не в поле редактирования — Esc закрывает попап.
    PanelKeyCatcher {
      id: editPanel
      anchors.fill: parent
      implicitHeight: column.implicitHeight
      blocked: root.mediaEditing
      onCloseRequested: root.close()

    Column {
      id: column
      anchors.fill: parent
      spacing: Style.space(10)

      Row {
        visible: !root.emptyLib
        spacing: Style.space(10)
        width: parent.width

        BorderSurface {
          width: Style.space(64)
          height: Style.space(64)
          radius: Style.spacing.labelGap
          color: Style.normalFillFor(root.bar.foreground, Commons.Color.accent)
          borderSpec: Border.controlSpec("normal", root.bar.foreground, Commons.Color.accent)

          // Decode the art at the size it is drawn, not the size the player
          // serves it at. The popup is built on every monitor at startup.
          SizedImage {
            anchors.fill: parent
            anchors.margins: Style.space(2)
            crop: true
            url: root.activePlayer && root.activePlayer.trackArtUrl ? root.activePlayer.trackArtUrl : ""
            visible: url != ""
          }

          Text {
            anchors.centerIn: parent
            visible: !root.activePlayer || !root.activePlayer.trackArtUrl
            text: "󰝚"
            color: root.bar.foreground
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.displayLarge
          }
        }

        Column {
          spacing: Style.space(4)
          width: parent.width - Style.space(74)

          Text {
            textFormat: Text.PlainText
            text: root.title || I18n.t("media.nothingPlaying")
            color: root.bar.foreground
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.subtitle
            font.bold: true
            elide: Text.ElideRight
            width: parent.width
          }

          Text {
            textFormat: Text.PlainText
            text: root.artist
            color: Qt.darker(root.bar.foreground, 1.3)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.bodySmall
            elide: Text.ElideRight
            width: parent.width
            visible: text !== ""
          }

          Text {
            textFormat: Text.PlainText
            text: root.activePlayer && root.activePlayer.trackAlbum ? root.activePlayer.trackAlbum : ""
            color: Qt.darker(root.bar.foreground, 1.6)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            width: parent.width
            visible: text !== ""
          }
        }
      }

      Row {
        anchors.horizontalCenter: parent.horizontalCenter
        spacing: Style.space(6)
        // Transport controls keep previous, play, next in every language,
        // matching their glyphs; media controls are not mirrored.
        LayoutMirroring.enabled: false
        LayoutMirroring.childrenInherit: true

        // Шафл: MPRIS Shuffle, мост держит перемешанную очередь, выключение
        // возвращает album/asc. Глиф один, состояние цветом.
        Button {
          iconText: String.fromCodePoint(0xF0397) // nf-md-shuffle (проверено рендером)
          foreground: root.activePlayer && root.activePlayer.shuffle
            ? Commons.Color.accent : Qt.darker(root.bar.foreground, 1.6)
          iconSize: Style.font.iconLarge
          horizontalPadding: Style.spacing.controlPaddingX
          verticalPadding: Style.spacing.controlPaddingY
          tooltipText: "shuffle queue"
          onClicked: if (root.activePlayer) root.activePlayer.shuffle = !(root.activePlayer.shuffle ?? false)
        }

        // Повтор: None → Playlist → Track → None, пишем в loopState моста.
        // Внимание: loopState в Quickshell — числовой enum MprisLoopState
        // (None=0, Track=1, Playlist=2), а не строка MPRIS "None"/"Track"/...
        // Глиф свой на режим (codepoints из cmap Nerd Font): repeat,
        // repeat-once, repeat-off — путаницы с «выкл» больше нет.
        Button {
          iconText: !root.activePlayer || root.activePlayer.loopState === MprisLoopState.None
            ? String.fromCodePoint(0xF0457) // nf-md-repeat-off
            : root.activePlayer.loopState === MprisLoopState.Track
              ? String.fromCodePoint(0xF0458) // nf-md-repeat-once
              : String.fromCodePoint(0xF0456) // nf-md-repeat
          foreground: root.activePlayer && root.activePlayer.loopState !== MprisLoopState.None
            ? Commons.Color.accent : Qt.darker(root.bar.foreground, 1.6)
          tooltipText: "repeat: off / playlist / one track"
          iconSize: Style.font.iconLarge
          horizontalPadding: Style.spacing.controlPaddingX
          verticalPadding: Style.spacing.controlPaddingY
          enabled: root.activePlayer !== null && !root.emptyLib
          opacity: enabled ? 1.0 : 0.4
          onClicked: {
            if (!root.activePlayer) return
            const cur = root.activePlayer.loopState
            root.activePlayer.loopState = cur === MprisLoopState.None ? MprisLoopState.Playlist
              : cur === MprisLoopState.Playlist ? MprisLoopState.Track : MprisLoopState.None
          }
        }

        Button {
          iconText: "󰒮"
          foreground: root.bar.foreground
          iconSize: Style.font.iconLarge
          horizontalPadding: Style.spacing.controlPaddingX
          verticalPadding: Style.spacing.controlPaddingY
          enabled: root.activePlayer && root.activePlayer.canGoPrevious && !root.emptyLib
          opacity: enabled ? 1.0 : 0.4
          onClicked: if (root.mediaService) root.mediaService.runAction("previous", false, root.mediaService.playerKey(root.activePlayer))
        }

        Button {
          iconText: root.activePlayer && root.activePlayer.isPlaying ? "󰏤" : "󰐊"
          foreground: root.bar.foreground
          iconSize: Style.font.iconLarge
          horizontalPadding: Style.spacing.controlPaddingX
          verticalPadding: Style.spacing.controlPaddingY
          enabled: root.activePlayer && (root.activePlayer.canTogglePlaying || root.activePlayer.canPlay || root.activePlayer.canPause) && !root.emptyLib
          opacity: enabled ? 1.0 : 0.4
          onClicked: if (root.mediaService) root.mediaService.runAction("playPause", false, root.mediaService.playerKey(root.activePlayer))
        }

        Button {
          iconText: "󰒭"
          foreground: root.bar.foreground
          iconSize: Style.font.iconLarge
          horizontalPadding: Style.spacing.controlPaddingX
          verticalPadding: Style.spacing.controlPaddingY
          enabled: root.activePlayer && root.activePlayer.canGoNext && !root.emptyLib
          opacity: enabled ? 1.0 : 0.4
          onClicked: if (root.mediaService) root.mediaService.runAction("next", false, root.mediaService.playerKey(root.activePlayer))
        }

        // Заливка: трей-иконка в конце ряда, последний в ряду транспорта. Не
        // прячется никогда; без истории заливок клик открывает диалог файлов,
        // иначе — панель.
        Button {
          iconText: String.fromCodePoint(0xF0552) // nf-md-upload (cmap + на глаз)
          foreground: root.uploadBusy ? Commons.Color.accent
            : root.uploadItems.length > 0 ? Qt.darker(root.bar.foreground, 1.2)
            : Qt.darker(root.bar.foreground, 1.6)
          iconSize: Style.font.iconLarge
          horizontalPadding: Style.spacing.controlPaddingX
          verticalPadding: Style.spacing.controlPaddingY
          tooltipText: "upload progress"
          onClicked: {
            // Экран загрузки открывает трей; сами кнопки выбора файлов
            // и папок живут внутри панели.
            root.sortMenuOpen = false
            root.uploadPanelOpen = !root.uploadPanelOpen
          }
        }

      }

      // Пустая библиотека: вместо мёртвых метаданных моста — одна внятная
      // подсказка, единственное живое действие остаётся «＋» в транспорте.
      Text {
        visible: root.emptyLib && root.editingTrack === null
        width: parent.width
        horizontalAlignment: Text.AlignHCenter
        textFormat: Text.PlainText
        text: "library is empty"
        color: Qt.darker(root.bar.foreground, 1.4)
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.caption
      }

      // ── перемотка ─────────────────────────────────────────────────────────
      // Позиция тикает сама (positionChanged от моста). Пока тянешь слайдер,
      // он держит свой liveValue и не дёргается от внешних обновлений, seek
      // уходит одним относительным вызовом по отпуску: Quickshell даёт
      // только seek(delta), абсолютный SetPosition gated по trackId.
      // У трека без duration в БД длина до прихода mpv-факта нулевая — не
      // прятать полоску вовсе, она пустой ползунком просто ждёт факт.
      Row {
        visible: !!root.activePlayer && !root.emptyLib && (root.trackLength > 0 || (root.activePlayer.canSeek ?? false))
        width: parent.width
        spacing: Style.space(6)

        Text {
          width: Style.space(34)
          height: Style.space(26)
          text: root.mmss(root.activePlayer ? root.activePlayer.position : 0)
          textFormat: Text.PlainText
          color: root.bar.foreground
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.caption
          verticalAlignment: Text.AlignVCenter
          horizontalAlignment: Text.AlignRight
        }

        PanelSlider {
          height: Style.space(26)
          width: parent.width - Style.space(86)
          bar: root.bar
          minimum: 0
          maximum: Math.max(1, root.trackLength)
          step: 1
          enabled: root.activePlayer && !!root.activePlayer.canSeek
          opacity: enabled ? 1.0 : 0.4
          value: root.activePlayer ? (root.activePlayer.position ?? 0) : 0

          // Писабельный position = наш SetPosition (абсолютный, gated по trackid).
          onReleased: function(v) {
            if (root.activePlayer && root.activePlayer.canSeek) root.activePlayer.position = v
          }
        }

        Text {
          width: Style.space(40)
          height: Style.space(26)
          text: root.mmss(root.trackLength)
          textFormat: Text.PlainText
          color: Qt.darker(root.bar.foreground, 1.4)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.caption
          verticalAlignment: Text.AlignVCenter
        }
      }

      // ── громкость ──────────────────────────────────────────────────────────
      // MPRIS Volume писабельный: мост гонит его в mpv и сам рапортует
      // обратное изменение (mpv-клавиши) через PropertiesChanged, так что
      // слайдер не разболтается от чужих рук.
      Row {
        visible: root.activePlayer !== null && root.activePlayer.volumeSupported
        width: parent.width
        spacing: Style.space(6)

        Text {
          width: Style.space(34)
          height: Style.space(26)
          text: "󰕾"
          textFormat: Text.PlainText
          color: root.bar.foreground
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.body
          verticalAlignment: Text.AlignVCenter
          horizontalAlignment: Text.AlignRight
        }

        PanelSlider {
          height: Style.space(26)
          width: parent.width - Style.space(86)
          bar: root.bar
          minimum: 0
          maximum: 1
          step: 0.05
          enabled: root.activePlayer && root.activePlayer.volumeSupported
          opacity: enabled ? 1.0 : 0.4
          value: root.activePlayer ? (root.activePlayer.volume ?? 1) : 1

          onMoved: function(v) {
            if (root.activePlayer && root.activePlayer.volumeSupported) root.activePlayer.volume = v
          }
        }

        Text {
          width: Style.space(40)
          height: Style.space(26)
          text: Math.round((root.activePlayer ? (root.activePlayer.volume ?? 1) : 1) * 100) + "%"
          textFormat: Text.PlainText
          color: Qt.darker(root.bar.foreground, 1.4)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.caption
          verticalAlignment: Text.AlignVCenter
        }
      }

      PanelSeparator {
        visible: root.isOurPlayer && root.library.length > 0
        foreground: root.bar.foreground
      }

      // ── плейлист библиотеки MusicLib ──────────────────────────────────────
      //
      // Клик по строке включает конкретный трек: OpenUri нашего MPRIS-моста.
      // Список в том же порядке, что и очередь моста (sort=album), поэтому
      // «next» после выбора продолжает идти по этому же списку. Секция видна
      // только когда активный плеер — мост (рубеж по имени на шине).
      // ── библиотечная строка: заливка через zenity; статус операции рядом ──
      // Статус правки метаданных, когда форма редактирования закрыта.
      // Заливка обзавелась своей панелью со сводным прогрессом — сюда
      // upload-статусы больше не пишем, чтобы "done: N tracks" не висело
      // поверх всех видов попапа.
      Text {
        visible: root.isOurPlayer && root.editingTrack === null && root.editStatus !== ""
        width: parent.width
        height: Style.space(26)
        verticalAlignment: Text.AlignVCenter
        textFormat: Text.PlainText
        elide: Text.ElideRight
        text: root.editStatus
        color: root.editError
          ? Commons.Color.accent : Qt.darker(root.bar.foreground, 1.4)
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.caption
      }

      // ── панель заливки: пофайловый прогресс на месте списка треков ────────
      Column {
        id: uploadPanelCol
        readonly property real upDownWidth: Style.space(40)
        visible: root.isOurPlayer && root.uploadPanelOpen
          && root.editingTrack === null
        width: parent.width
        spacing: Style.space(4)

        // Сводный прогресс очереди: счётчик и тонкая полоска.
        Row {
          width: parent.width
          spacing: Style.space(6)

          Text {
            textFormat: Text.PlainText
            text: root.uploadSummary
            color: Qt.darker(root.bar.foreground, 1.4)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            height: parent.height
            verticalAlignment: Text.AlignVCenter
            width: parent.width - addFilesBtn.implicitWidth - addFolderBtn.implicitWidth
              - (root.uploadBusy ? cancelBtn.implicitWidth : 0)
              - (root.uploadFail > 0 && !root.uploadBusy ? clearFailedBtn.implicitWidth : 0)
              - (root.uploadItems.length > 0 && !root.uploadBusy ? clearAllBtn.implicitWidth : 0)
              - Style.space(18)
          }

          Button {
            id: clearFailedBtn
            visible: !root.uploadBusy && root.uploadFail > 0
            height: Style.space(26)
            fontSize: Style.font.bodySmall
            text: "clear failed"
            foreground: root.bar.foreground
            onClicked: root.clearUploadRows(["fail"])
          }

          Button {
            id: clearAllBtn
            visible: !root.uploadBusy && root.uploadItems.length > 0
            height: Style.space(26)
            fontSize: Style.font.bodySmall
            text: "clear all"
            foreground: root.bar.foreground
            onClicked: root.clearUploadRows(null)
          }

          Button {
            id: cancelBtn
            visible: root.uploadBusy
            height: Style.space(26)
            fontSize: Style.font.bodySmall
            text: "cancel"
            foreground: root.bar.foreground
            onClicked: root.uploadCancel()
          }

          // Два способа пополнить очередь на просмотре: «＋» файлы,
          // вторая кнопка — папка, заливается рекурсивно (find).
          Button {
            id: addFilesBtn
            height: Style.space(26)
            iconText: "󰐕"
            iconSize: Style.font.caption
            tooltipText: "add files to the queue"
            foreground: root.bar.foreground
            enabled: !root.uploadBusy
            opacity: enabled ? 1.0 : 0.4
            onClicked: {
              editStatus = ""
              root.uploadPick()
            }
          }

          Button {
            id: addFolderBtn
            height: Style.space(26)
            iconText: String.fromCodePoint(0xF07C) // nf-fa-folder-open (проверено рендером)
            iconSize: Style.font.caption
            tooltipText: "add a folder (audio files inside, recursively)"
            foreground: root.bar.foreground
            enabled: !root.uploadBusy
            opacity: enabled ? 1.0 : 0.4
            onClicked: {
              editStatus = ""
              root.uploadPickFolder()
            }
          }
        }

        // Тонкая полоска сводного прогресса очереди: воздух сверху и снизу,
        // чтобы не липла к шапке и к списку файлов.
        Item {
          width: parent.width
          height: Style.space(15)

          Rectangle {
            anchors { top: parent.top; left: parent.left; right: parent.right; topMargin: Style.space(4) }
            height: Style.space(5)
            radius: Style.space(2)
            color: Qt.rgba(root.bar.foreground.r, root.bar.foreground.g, root.bar.foreground.b, 0.15)
          }

          Rectangle {
            anchors { top: parent.top; left: parent.left; topMargin: Style.space(4) }
            width: parent.width * root.uploadFrac
            height: Style.space(5)
            radius: Style.space(2)
            color: root.uploadBusy ? Commons.Color.accent : root.bar.foreground
            opacity: root.uploadBusy ? 1.0 : 0.5
            Behavior on width {
              enabled: !root.bar || root.bar.foregroundAnimationEnabled
              NumberAnimation { duration: Style.duration(120) }
            }
          }
        }

        Flickable {
          id: uploadRowsFlick
          width: parent.width
          // Тот же потолок, что у плейлиста: пачки бывают десятками файлов,
          // без ограничения панель распахивает окно на весь экран.
          height: Math.min(rowsColumn.implicitHeight, Style.space(196))
          contentHeight: rowsColumn.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds

          Column {
            id: rowsColumn
            width: parent.width
            spacing: Style.space(1)

            Repeater {
              model: root.uploadItems
              Row {
                required property var modelData
                required property int index
                width: uploadPanelCol.width
                spacing: Style.space(6)
                height: Style.space(26)

                Text {
                  textFormat: Text.PlainText
                  text: modelData.state === "uploading" ? "→  " + modelData.name
                    : modelData.state === "pending" ? "·  " + modelData.name
                    : modelData.state === "ok" ? "✓  " + modelData.name
                    : "✕  " + modelData.name
                  color: modelData.state === "uploading" ? root.bar.foreground
                    : modelData.state === "ok" ? Qt.darker(root.bar.foreground, 1.6)
                    : modelData.state === "fail" ? Commons.Color.accent
                    : Qt.darker(root.bar.foreground, 1.3)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                  height: parent.height
                  verticalAlignment: Text.AlignVCenter
                  width: parent.width - uploadPanelCol.upDownWidth - Style.space(6)
                }

                Text {
                  textFormat: Text.PlainText
                  readonly property real pct: {
                    // Воркер владеет строкой по индексу (✕ на ходу залочен —
                    // индексы стабильны). Ничего не бегет — pct по состоянию.
                    const ws = root.uploadWorkers
                    for (let w = 0; w < ws.length; w++) {
                      const wk = ws[w]
                      if (wk.running && wk.itemId === index) return wk.pct
                    }
                    return modelData.state === "ok" ? 100 : 0
                  }
                  // Байты дошли до 100%, но сервер ещё конвертирует и пишет
                  // базу — до ответа это не «готово», а конвертация.
                  text: modelData.state === "uploading"
                    ? (pct < 100
                        ? "u " + pct + "%"
                        // Фаза конвертации: честный процент из push-канала;
                        // до первого тика — «c ·».
                        : "c " + (modelData.name in root.convertMap
                          ? root.convertMap[modelData.name] : "·") + "%")
                    : modelData.state === "ok" ? "✓"
                    : modelData.state === "fail" ? "✕" : "—"
                  color: modelData.state === "fail" ? Commons.Color.accent
                    : Qt.darker(root.bar.foreground, 1.4)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  height: parent.height
                  verticalAlignment: Text.AlignVCenter
                  horizontalAlignment: Text.AlignRight
                }

                // Убрать строку: только для готовых и провальных — очередь
                // на ходу не редактируется.
                Button {
                  visible: modelData.state === "ok" || modelData.state === "fail"
                  enabled: !root.uploadBusy
                  opacity: enabled ? 1.0 : 0.4
                  iconText: "✕"
                  iconSize: Style.font.body
                  height: parent.height
                  horizontalPadding: Style.space(6)
                  verticalPadding: 0
                  foreground: Qt.darker(root.bar.foreground, 1.3)
                  onClicked: root.removeUploadRow(index)
                }
              }
            }
          }
        }
      }

      // Поиск и сортировка — локальные, по уже скачанному списку: в попапе
      // мгновенный отклик важнее свежести данных, список обновится при
      // следующем открытии.
      Row {
        visible: root.isOurPlayer && root.library.length > 0 && root.editingTrack === null
          && !root.uploadPanelOpen
        height: Style.space(30)
        width: parent.width
        spacing: Style.space(6)

        TextField {
          id: filterField
          width: Math.max(Style.space(120),
            parent.width - sortCycle.implicitWidth - orderBtn.implicitWidth - Style.space(12))
          height: parent.height
          placeholderText: "search…"
          foreground: root.bar.foreground
          font.family: root.bar.fontFamily
          // Esc: сначала просто снимаем фокус с поиска, попап не закрываем.
          Keys.onEscapePressed: filterField.focus = false
        }

        Button {
          id: sortCycle
          height: parent.height
          text: root.sortLabel
          foreground: root.sortMenuOpen ? Commons.Color.accent : root.bar.foreground
          onClicked: root.sortMenuOpen = !root.sortMenuOpen
        }

        // Направление текущего режима: ↑ алфавит/старые, ↓ обратно.
        // Свой дефолт на режим ставит cycleSort, тут только доигрывается.
        Button {
          id: orderBtn
          height: parent.height
          iconText: root.orderDesc ? "↓" : "↑"
          foreground: root.orderDesc ? Commons.Color.accent : root.bar.foreground
          onClicked: root.orderDesc = !root.orderDesc
        }
      }

      // Меню режимов сортировки: обычного <select> в QML нет, а вложить
      // в попап ещё одно popup-окно нельзя (окно привязывается только к
      // панели), поэтому честный дропдаун рисуем на месте плейлиста:
      // идёт выбор — список треков заменяется списком режимов.
      Column {
        id: sortMenu
        visible: root.isOurPlayer && root.sortMenuOpen && root.editingTrack === null
        width: parent.width
        spacing: Style.space(4)

        Repeater {
          model: root.sortLabels
          Button {
            required property string modelData
            required property int index
            width: sortMenu.width
            height: Style.space(34)
            text: modelData + (root.sortIndex === index ? "  ✓" : "")
            selected: root.sortIndex === index
            foreground: root.bar.foreground
            onClicked: root.pickSort(index)
          }
        }
      }


      Flickable {
        id: trackFlick
        visible: root.isOurPlayer && root.playlist.length > 0 && root.editingTrack === null
          && !root.sortMenuOpen && !root.uploadPanelOpen
        width: parent.width
        // Потолок списка задаёт высоту окна: 196 px ≈ 5 строк (38px + 1px
        // spacer каждая), окно компактнее на высоту одной строки.
        height: Math.min(trackColumn.implicitHeight, Style.space(196))
        contentHeight: trackColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        ScrollBar.vertical: ScrollBar {
          policy: trackFlick.contentHeight > trackFlick.height ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
        }

        Column {
          id: trackColumn
          width: parent.width - Style.space(10)
          spacing: Style.space(1)

          Repeater {
            model: root.playlist

            Item {
              required property var modelData
              required property int index

              // Подсветка «сейчас играет»: currentPlaylistRow уже решил, какая
              // строка текущая (по id от моста, иначе по уникальным тегам) —
              // здесь только раскраска.
              readonly property bool isCurrent: root.currentPlaylistRow === index

              // Штамп к строке в режимах, где сортировка идёт по времени: «Recent» —
              // когда последний раз слушали, «Newest» — когда залили. Без него
              // порядок Newest выглядит случайным: названия-то у всех разные,
              // а что именно сортирует — видно только по дате. Сервер хранит
              // время в UTC-ISO, Date читает его как UTC и форматирует уже в
              // местном времени, без секунд.
              readonly property string stampLabel: {
                const raw = root.sortIndex === 1 ? modelData.lastPlayed
                  : root.sortIndex === 2 ? modelData.createdAt : null
                return raw ? Qt.formatDateTime(new Date(raw), "dd.MM.yy HH:mm") : ""
              }

              readonly property real pad: Style.space(6)

              width: trackColumn.width
              height: Style.space(38)

              BorderSurface {
                x: parent.pad
                anchors.verticalCenter: parent.verticalCenter
                width: Style.space(30)
                height: Style.space(30)
                radius: Style.spacing.labelGap
                color: Style.normalFillFor(root.bar.foreground, Commons.Color.accent)

                SizedImage {
                  anchors.fill: parent
                  anchors.margins: Style.space(1)
                  crop: true
                  // Превью с сервера (?w=) вместо полного джепега: до 200
                  // строк за попап, а байт вместо megabait'ов.
                  url: modelData.coverUrl ? root.server + modelData.coverUrl + "?w=64" : ""
                  visible: url != ""
                }

                Text {
                  anchors.centerIn: parent
                  visible: !(modelData.coverUrl)
                  textFormat: Text.PlainText
                  text: "󰝚"
                  color: root.bar.foreground
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.body
                }
              }

              Item {
                x: parent.pad + Style.space(38)
                anchors.verticalCenter: parent.verticalCenter
                width: parent.width - parent.pad * 2 - Style.space(38)
                height: Style.space(38)

                Column {
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(1)

                  Text {
                    textFormat: Text.PlainText
                    text: modelData.title || modelData.filename
                    color: isCurrent ? Commons.Color.accent : root.bar.foreground
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.bold: isCurrent
                    elide: Text.ElideRight
                    width: trackColumn.width - Style.space(56)
                  }

                  Text {
                    textFormat: Text.PlainText
                    text: (modelData.artist || "")
                      + (stampLabel !== ""
                        ? (modelData.artist ? " • " : "") + stampLabel : "")
                    color: Qt.darker(root.bar.foreground, 1.4)
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                    width: trackColumn.width - Style.space(56)
                    visible: text !== ""
                  }
                }
              }

              MouseArea {
                id: rowMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                acceptedButtons: Qt.LeftButton | Qt.RightButton
                // Левый — играть сразу (OpenUri), правый — форма правки/удаления.
                onClicked: function(mouse) {
                  if (!root.activePlayer) return
                  if (mouse.button === Qt.RightButton) root.openEditor(modelData)
                  else root.activePlayer.openUri(root.server + modelData.audioUrl)
                }
              }

              Item {
                // Карандаш — не только подсказка: клик (левый или правый)
                // открывает форму правки. Живёт над строковым MouseArea,
                // поэтому перехватывает нажатия себе.
                visible: rowMouse.containsMouse
                anchors.right: parent.right
                anchors.rightMargin: parent.pad + Style.space(2)
                anchors.verticalCenter: parent.verticalCenter
                width: Style.space(26)
                height: Style.space(30)

                Text {
                  anchors.centerIn: parent
                  text: "󰏫"
                  textFormat: Text.PlainText
                  color: editPencil.containsMouse ? Commons.Color.accent : Qt.darker(root.bar.foreground, 1.5)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.body
                }

                MouseArea {
                  id: editPencil
                  anchors.fill: parent
                  // Без своего hover-трака: иначе ховер перетекает со строки
                  // на карандаш и обратно — строка прячет карандаш на его же
                  // курсоре и тот моргает. Кликам это не мешает.
                  cursorShape: Qt.PointingHandCursor
                  acceptedButtons: Qt.LeftButton | Qt.RightButton
                  onClicked: root.openEditor(modelData)
                }
              }
            }
          }
        }
      }

      Text {
        visible: !root.uploadPanelOpen && root.isOurPlayer && root.library.length > 0 && root.playlist.length === 0 && root.editingTrack === null
        width: parent.width
        textFormat: Text.PlainText
        text: root.sortIndex === 1 && filterField.text.trim() === ""
          ? "nothing played yet" : "nothing found"
        color: Qt.darker(root.bar.foreground, 1.6)
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.caption
        horizontalAlignment: Text.AlignHCenter
      }

      // ── форма правки трека: PATCH и DELETE с подтверждением ───────────────
      Column {
        visible: root.editingTrack !== null
        width: parent.width
        spacing: Style.space(6)

        Row {
          width: parent.width
          height: Style.space(26)
          spacing: Style.space(6)

          Button {
            height: Style.space(26)
            text: "←  back to list"
            foreground: root.bar.foreground
            onClicked: {
              editingTrack = null
              confirmDelete = false
              editStatus = ""
              editError = false
            }
          }
        }

        // Подписи над полями: плейсхолдеры свои функции отдали. Поля, где
        // пустое значение стирает метаданные, честно об этом говорят.
        Column {
          width: parent.width
          spacing: Style.space(2)

          Text {
            text: "title"
            color: Qt.darker(root.bar.foreground, 1.5)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
          }

          TextField {
            id: editTitle
            width: parent.width
            height: Style.space(28)
            foreground: root.bar.foreground
            font.family: root.bar.fontFamily
            text: root.editingTrack ? (root.editingTrack.title || "") : ""
            Keys.onEscapePressed: root.editingTrack = null
          }
        }

        Column {
          width: parent.width
          spacing: Style.space(2)

          Text {
            text: "artist"
            color: Qt.darker(root.bar.foreground, 1.5)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
          }

          TextField {
            id: editArtist
            width: parent.width
            height: Style.space(28)
            foreground: root.bar.foreground
            font.family: root.bar.fontFamily
            text: root.editingTrack ? (root.editingTrack.artist || "") : ""
            Keys.onEscapePressed: root.editingTrack = null
          }
        }

        Column {
          width: parent.width
          spacing: Style.space(2)

          Text {
            text: "album"
            color: Qt.darker(root.bar.foreground, 1.5)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
          }

          TextField {
            id: editAlbum
            width: parent.width
            height: Style.space(28)
            foreground: root.bar.foreground
            font.family: root.bar.fontFamily
            text: root.editingTrack ? (root.editingTrack.album || "") : ""
            Keys.onEscapePressed: root.editingTrack = null
          }
        }

        Column {
          width: parent.width
          spacing: Style.space(2)

          Text {
            text: "genre"
            color: Qt.darker(root.bar.foreground, 1.5)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
          }

          TextField {
            id: editGenre
            width: parent.width
            height: Style.space(28)
            foreground: root.bar.foreground
            font.family: root.bar.fontFamily
            text: root.editingTrack ? (root.editingTrack.genre || "") : ""
            Keys.onEscapePressed: root.editingTrack = null
          }
        }

        // save слева, delete прижат к правому краю окна: Row не умеет
        // распихивать края, поэтому просто Item с двумя якорями.
        Item {
          width: parent.width
          height: Style.space(28)

          Button {
            anchors.left: parent.left
            height: parent.height
            text: "save"
            foreground: root.bar.foreground
            onClicked: root.saveEdit()
          }

          Button {
            anchors.right: parent.right
            height: parent.height
            text: root.confirmDelete ? "really delete?" : "delete"
            foreground: root.confirmDelete ? Commons.Color.accent : root.bar.foreground
            onClicked: root.deleteTrack()
          }
        }

        Text {
          visible: root.editStatus !== ""
          width: parent.width
          textFormat: Text.PlainText
          text: root.editStatus
          elide: Text.ElideRight
          color: root.editError ? Commons.Color.accent : Qt.darker(root.bar.foreground, 1.4)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.caption
        }
      }

      PanelSeparator {
        visible: root.sourcePlayers.length > 1
        foreground: root.bar.foreground
      }

      Column {
        id: sourceList
        visible: root.sourcePlayers.length > 1
        width: parent.width
        spacing: Style.space(4)

        Repeater {
          model: root.sourcePlayers

          BorderSurface {
            id: sourceRow
            required property var modelData

            readonly property var player: modelData
            readonly property bool selected: root.activePlayer && player
              && root.mediaService.playerKey(root.activePlayer) === root.mediaService.playerKey(player)
            readonly property string sourceTitle: player ? (player.trackTitle || player.identity || player.desktopEntry || I18n.t("media.mediaSource")) : I18n.t("media.mediaSource")
            readonly property string sourceDetail: player && player.trackArtist ? player.trackArtist : (player && player.identity ? player.identity : "")

            width: sourceList.width
            height: sourceInner.implicitHeight + Style.space(10)
            radius: Style.spacing.labelGap
            color: selected ? Style.selectedFillFor(root.bar.foreground, Commons.Color.accent) : "transparent"
            borderSpec: selected ? Border.controlSpec("normal", root.bar.foreground, Commons.Color.accent) : Border.none()

            Row {
              id: sourceInner
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.leftMargin: sourceRow.borderLeft + Style.space(8)
              anchors.rightMargin: sourceRow.borderRight + Style.space(8)
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                text: sourceRow.player && sourceRow.player.isPlaying ? "󰏤" : "󰐊"
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                width: Style.space(18)
                horizontalAlignment: Text.AlignHCenter
                anchors.verticalCenter: parent.verticalCenter
              }

              Column {
                width: parent.width - Style.space(26)
                spacing: Style.space(1)
                anchors.verticalCenter: parent.verticalCenter

                Text {
                  textFormat: Text.PlainText
                  text: sourceRow.sourceTitle
                  color: root.bar.foreground
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  font.bold: sourceRow.selected
                  elide: Text.ElideRight
                  width: parent.width
                }

                Text {
                  textFormat: Text.PlainText
                  text: sourceRow.sourceDetail
                  color: Qt.darker(root.bar.foreground, 1.5)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                  width: parent.width
                  visible: text !== ""
                }
              }
            }

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: if (root.mediaService) root.mediaService.selectPlayer(root.mediaService.playerKey(sourceRow.player))
            }
          }
        }
      }
    }
    } // PanelKeyCatcher
  }
}
