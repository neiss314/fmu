{$MODE objfpc}

program fmu;

{$H+}

uses
  crt,
  Classes,
  SysUtils,
  SHA1 in 'SHA1\SHA1.pp',       // Модуль для вычисления SHA1-хеша (подключаемый файл)
  ziputils in 'unzip\ziputils.pp', // Вспомогательные функции для работы с ZIP
  Unzip32 in 'unzip\Unzip32.pp',   // Основной модуль для распаковки ZIP-архивов
  jsontools in 'JSON\jsontools.pp', // Модуль для парсинга и генерации JSON
  commandline in 'CommandLine\CommandLine.pp', // Модуль для разбора параметров командной строки
  WinInet;

const
  JSONInfoFull = 'https://mods.factorio.com/api/mods/';
  // Базовые URL для получения информации о модах и скачивания файлов
  ModDownloadURL = 'https://mods-storage.re146.dev/';
  // Зеркало для скачивания (добавлено в релизных exe)
  IgnoredMods: array[0..4] of string = ('base', 'space-age', 'quality', 'recycler', 'elevated-rails');
  // Список модов, которые игнорируются при обработке зависимостей (встроенные моды Factorio)
  // Версия программы
  Version = '1.0.1f';

  // Размер буфера для чтения данных (используется при работе с файлами и сетью)
  BUFFER_SIZE = 65535;
  // Таймаут сетевых операций WinInet, мс (соединение / отправка / чтение)
  NET_TIMEOUT_MS = 30000;
  // User-Agent для HTTP-запросов (имитация браузера)
  strUserAgentDefault = 'Mozilla/5.0 (Windows; U; MSIE 7.0; Windows NT 6.0; en-US)';
  // Флаги для WinInet: не использовать кэш, всегда загружать заново
  dwFlags = INTERNET_FLAG_RELOAD or INTERNET_FLAG_NO_CACHE_WRITE;

var
  GlobalInetSession: HINTERNET = nil; // Глобальный сеанс WinInet (открывается один раз)
  GetStartDir: string;
  // Рабочая папка, в которой ищем моды (передаётся через параметр -P)
  IncludeRecommended: Boolean = False;
  // Скачивать ли рекомендованные моды (ключ -R); используется и при разборе зависимостей скачанных модов

type
  // Указатель на запись TModInfo
  PModInfo = ^TModInfo;

  // Структура для хранения информации о моде
  TModInfo = record
    ModName: string;      // Имя мода
    CurrentVer: string;   // Текущая версия (из локального ZIP)
    LatestVer: string;    // Последняя доступная версия (из API)
    ExpectedSHA1: string; // Ожидаемый SHA1 (из API, для проверки целостности)
    FileName: string;     // Полный путь к локальному ZIP-файлу этого мода
  end;

  // Процедура для вывода сообщения с заданным цветом текста
  procedure Msg(const s: string; attr: Word);
  var
    savedAttr: Word;

  // Внутренняя процедура установки цвета текста и фона
    procedure SetTextColor(attr: Word);
    begin
      TextColor(attr and $0F);          // младшие 4 бита – цвет текста
      TextBackground((attr shr 4) and $07); // следующие 3 бита – цвет фона
    end;

  begin
    savedAttr := TextAttr;               // сохраняем текущие атрибуты
    SetTextColor(attr);                  // устанавливаем нужный цвет
    WriteLn(s);                           // выводим строку
    TextAttr := savedAttr;                // восстанавливаем атрибуты
  end;

  // Функция вычисления SHA1 для файла
  // Возвращает строку с хешем (40 символов) или пустую строку в случае ошибки
  function CalculateFileSHA1(const FileName: string): string;
  var
    SHA1Digest: TSHA1Digest;
  begin
    Result := '';
    if FileExists(FileName) then
    begin
      SHA1Digest := SHA1File(FileName, BUFFER_SIZE * 2); // читаем файл блоками по 128K
      Result := SHA1Print(SHA1Digest);                   // преобразуем в шестнадцатеричную строку
    end;
  end;

  // Функция извлечения файла из ZIP-архива в поток
  // Параметры:
  //   fStream - поток, в который будет записано содержимое файла (дописывается с текущей позиции)
  //   fZipFilePath - путь к ZIP-архиву
  //   fUnpackedFile - имя файла внутри архива (поиск идёт по маске '*' + имя, т.е. в любой подпапке)
  // Возвращает True при успешном извлечении (прочитан хотя бы 1 байт и не было ошибок чтения), иначе False
  function UnzipInStream(fStream: TStream; const fZipFilePath, fUnpackedFile: string): Boolean;
  var
    UnZipper: unzFile;               // дескриптор открытого ZIP-архива
    zfinfos: unz_file_info_ptr;       // указатель на информацию о файле в архиве
    li_SizeRead: LongInt;             // количество прочитанных байт за один раз
    TotalRead: Int64;                 // общий размер извлечённого файла
    FBuffer: array[0..BUFFER_SIZE - 1] of Byte; // буфер для чтения
    NameBuf: array[0..511] of AnsiChar;         // буфер под имя файла для unzGetCurrentFileInfo
    zipArchive, SearchingFile: String; // имена в ANSI-кодировке для unzOpen
    FileOpened: Boolean;
  begin
    Result := False;
    // Преобразуем имена (требуется библиотекой unzip)
    zipArchive := UTF8Encode(fZipFilePath);
    // Добавляем '*' в начале, чтобы найти файл в любой подпапке (структура Factorio: modname_version/info.json)
    SearchingFile := UTF8Encode('*' + fUnpackedFile);
    UnZipper := unzOpen(PChar(zipArchive)); // открываем архив
    if UnZipper = nil then
    begin
      Exit; // битый архив / не удалось открыть
    end;
    FileOpened := False;
    try
      // Ищем нужный файл внутри архива (по маске)
      if unzLocateFile(UnZipper, PAnsiChar(SearchingFile)) <> UNZ_OK then
      begin
        Exit;
      end;
      if unzOpenCurrentFile(UnZipper) <> UNZ_OK then // открываем текущий файл для чтения
      begin
        Exit;
      end;
      FileOpened := True;
      New(zfinfos);                            // выделяем память под информацию о файле
      try
        // Получаем информацию о файле (не используется, но требуется для корректной работы).
        // Буфер имени должен быть настоящим буфером, а не SizeOf(string) = размер указателя.
        unzGetCurrentFileInfo(UnZipper, zfinfos, @NameBuf[0], SizeOf(NameBuf), nil, 0, nil, 0);
        TotalRead := 0;
        // Читаем данные из архива блоками прямо в целевой поток, пока не достигнем конца
        repeat
          li_SizeRead := unzReadCurrentFile(UnZipper, @FBuffer[0], SizeOf(FBuffer));
          if li_SizeRead < 0 then
          begin
            Exit; // ошибка чтения/распаковки – результат не считаем валидным
          end;
          if li_SizeRead = 0 then
          begin
            Break; // конец файла
          end;
          fStream.WriteBuffer(FBuffer[0], li_SizeRead);
          Inc(TotalRead, li_SizeRead);
        until False;
        Result := TotalRead > 0;
      finally
        Dispose(zfinfos); // освобождаем память
      end;
    finally
      if FileOpened then
      begin
        unzCloseCurrentFile(UnZipper); // закрываем текущий файл
      end;
      unzClose(UnZipper);             // закрываем архив
    end;
  end;

  // Проверяет, является ли файл корректным ZIP-архивом (проверка сигнатуры PK в начале)
  function IsValidZipFile(const fFileName: string): Boolean;
  var
    FS: TFileStream;
    Sig: array[0..1] of Byte;
  begin
    Result := False;
    if not FileExists(fFileName) then
    begin
      Exit;
    end;
    try
      FS := TFileStream.Create(fFileName, fmOpenRead or fmShareDenyNone);
      try
        if FS.Read(Sig[0], 2) = 2 then
        begin
          Result := (Sig[0] = $50) and (Sig[1] = $4B); // первые два байта = 'P','K'
        end;
      finally
        FS.Free;
      end;
    except
      Result := False; // при ошибке считаем файл невалидным
    end;
  end;

  // URL-кодирование строки (замена небезопасных символов на %XX)
  function UrlEncode(const s: string): string;
  const
    SafeChars = ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~'];
  var
    i: Integer;
    c: Char;
  begin
    Result := '';
    for i := 1 to Length(s) do
    begin
      c := s[i];
      if c in SafeChars then
      begin
        Result := Result + c;
      end
      else if c = ' ' then
      begin
        Result := Result + '%20';
      end
      else
      begin
        Result := Result + '%' + IntToHex(Ord(c), 2);
      end;
    end;
  end;

  // Загружает данные из URL в поток (без сохранения в файл)
  // Возвращает True при успешной загрузке (размер > 0)
  function DownloadToStream(const fURL: string; fDLStream: TStream): Boolean;
  var
    hSession, hFile: HINTERNET;
    Buffer: array[0..BUFFER_SIZE - 1] of Byte;
    BytesRead: DWORD;
    StatusCode: DWORD;
    StatusSize: DWORD;
    Index: DWORD = 0;
    DownloadedSize: Int64 = 0;
  begin
    Result := False;
    fDLStream.Size := 0;
    fDLStream.Position := 0;
    hSession := GlobalInetSession; // используем глобальную сессию
    if hSession = nil then
    begin
      WriteLn('Failed to initialize internet connection');
      Exit;
    end;
    // Открываем URL
    hFile := InternetOpenUrl(hSession, PChar(fURL), nil, 0, dwFlags, 0);
    if hFile = nil then
    begin
      WriteLn('Failed to connect to server');
      Exit;
    end;
    try
      // Получаем HTTP-статус ответа
      StatusSize := SizeOf(StatusCode);
      if not HttpQueryInfo(hFile, HTTP_QUERY_STATUS_CODE or HTTP_QUERY_FLAG_NUMBER, @StatusCode, StatusSize, Index) then
      begin
        WriteLn('Failed to query HTTP status');
        Exit;
      end;
      // Проверяем, что статус успешный (2xx)
      if (StatusCode < 200) or (StatusCode >= 300) then
      begin
        WriteLn('HTTP error: ', StatusCode);
        Exit;
      end;
      // Читаем данные блоками
      while True do
      begin
        if not InternetReadFile(hFile, @Buffer, SizeOf(Buffer), BytesRead) then
        begin
          WriteLn('Failed to read from server');
          Exit;
        end;
        if BytesRead = 0 then
        begin
          Break;
        end; // конец данных
        fDLStream.WriteBuffer(Buffer, BytesRead);
        Inc(DownloadedSize, BytesRead);
      end;
      // Если что-то скачали – успех
      if DownloadedSize > 0 then
      begin
        fDLStream.Position := 0;
        Result := True;
      end
      else
      begin
        WriteLn('Download failed (empty response)');
        fDLStream.Size := 0;
      end;
    finally
      InternetCloseHandle(hFile);
    end;
  end;

  // Скачивает URL в файл fFileName, отображает прогресс.
  // Возвращает True, если данные получены и записаны (размер > 0). Файл при ошибке может остаться – удаляет вызывающий.
  function FetchToFile(const fURL, fFileName: string; out fSize: Int64): Boolean;
  var
    hFile: HINTERNET;
    FS: TFileStream;
    Buffer: array[0..BUFFER_SIZE - 1] of Byte;
    BytesRead: DWORD;
    StatusCode: DWORD;
    StatusSize: DWORD;
    Index: DWORD;
    ContentLength: Int64;          // полный размер файла (если известен), иначе -1
    ContentLengthDW: DWORD;
    ContentSize: DWORD;
  begin
    Result := False;
    fSize := 0;
    hFile := InternetOpenUrl(GlobalInetSession, PChar(fURL), nil, 0, dwFlags, 0);
    if hFile = nil then
    begin
      WriteLn('Failed to connect to server');
      Exit;
    end;
    try
      // Получаем статус ответа
      Index := 0;
      StatusSize := SizeOf(StatusCode);
      if not HttpQueryInfo(hFile, HTTP_QUERY_STATUS_CODE or HTTP_QUERY_FLAG_NUMBER, @StatusCode, StatusSize, Index) then
      begin
        WriteLn('Failed to query HTTP status');
        Exit;
      end;

      if (StatusCode < 200) or (StatusCode >= 300) then
      begin
        WriteLn('HTTP error: ', StatusCode);
        Exit;
      end;

      // Пытаемся узнать размер файла из заголовка Content-Length
      // (Index обнуляем перед каждым запросом – это in/out параметр)
      Index := 0;
      ContentLengthDW := 0;
      ContentSize := SizeOf(ContentLengthDW);
      if HttpQueryInfo(hFile, HTTP_QUERY_CONTENT_LENGTH or HTTP_QUERY_FLAG_NUMBER, @ContentLengthDW, ContentSize, Index) then
      begin
        ContentLength := ContentLengthDW;
      end
      else
      begin
        ContentLength := -1;
      end; // размер неизвестен

      // Создаём файл для записи
      FS := TFileStream.Create(fFileName, fmCreate);
      try
        // Читаем данные и отображаем прогресс
        while True do
        begin
          if not InternetReadFile(hFile, @Buffer, SizeOf(Buffer), BytesRead) then
          begin
            if fSize > 0 then
            begin
              WriteLn; // уходим со строки прогресса
            end;
            WriteLn('Failed to read from server');
            Exit;
          end;
          if BytesRead = 0 then
          begin
            Break;
          end;
          FS.WriteBuffer(Buffer, BytesRead);
          Inc(fSize, BytesRead);

          // Вывод прогресса в консоль (одна строка обновляется)
          if ContentLength > 0 then
          begin
            if ContentLength < 1024 * 1024 then // размер в килобайтах
            begin
              Write(#13, '  Downloaded: ', fSize div 1024, ' KB / ', ContentLength div 1024, ' KB (',
                (fSize * 100) div ContentLength, '%)');
            end
            else // размер в мегабайтах
            begin
              Write(#13, '  Downloaded: ', fSize div (1024 * 1024), ' MB / ', ContentLength div (1024 * 1024),
                ' MB (', (fSize * 100) div ContentLength, '%)');
            end;
          end
          else
          begin
            if fSize < 1024 * 1024 then
            begin
              Write(#13, '  Downloaded: ', fSize div 1024, ' KB');
            end
            else
            begin
              Write(#13, '  Downloaded: ', fSize div (1024 * 1024), ' MB');
            end;
          end;
        end;
        if fSize > 0 then
        begin
          WriteLn; // переход на новую строку после завершения прогресса
          Result := True;
        end
        else
        begin
          WriteLn('Download failed (empty response)');
        end;
      finally
        FS.Free;
      end;
    finally
      InternetCloseHandle(hFile);
    end;
  end;

  // Загружает файл из URL на диск, проверяет ZIP-сигнатуру и SHA1 (если fExpectedSHA1 не пустой).
  // Скачивание идёт во временный файл (*.part); итоговый файл появляется только после успешной проверки,
  // поэтому оборванная или битая загрузка никогда не остаётся в папке модов и не затирает существующий файл.
  // Возвращает True, если итоговый файл сохранён и проверен.
  function DownloadFile(const fURL, fSaveToFileName, fExpectedSHA1: string): Boolean;
  var
    TmpFileName, ComputedSHA1: string;
    DownloadedSize: Int64;
    Fetched: Boolean;
  begin
    Result := False;
    if GlobalInetSession = nil then
    begin
      WriteLn('Failed to initialize internet connection');
      Exit;
    end;

    TmpFileName := fSaveToFileName + '.part';
    DownloadedSize := 0;
    try
      Fetched := FetchToFile(fURL, TmpFileName, DownloadedSize);
    except
      on E: Exception do
      begin
        WriteLn('Download error: ', E.Message);
        Fetched := False;
      end;
    end;

    if not Fetched then
    begin
      Msg('  Download failed', $0C); // красный цвет
      DeleteFile(TmpFileName);
      Exit;
    end;

    if not IsValidZipFile(TmpFileName) then
    begin
      WriteLn('Warning: downloaded file is not a valid ZIP archive');
      DeleteFile(TmpFileName);
      Exit;
    end;
    WriteLn('  Downloaded: ', DownloadedSize, ' bytes');

    ComputedSHA1 := CalculateFileSHA1(TmpFileName);
    if ComputedSHA1 = '' then
    begin
      WriteLn('Failed to calculate SHA1, deleting file');
      DeleteFile(TmpFileName);
      Exit;
    end;

    if fExpectedSHA1 <> '' then
    begin
      if SameText(ComputedSHA1, fExpectedSHA1) then
      begin
        Msg('  SHA1 check passed', $0A); // зелёный
      end
      else
      begin
        Msg('  SHA1 mismatch!', $0C); // красный
        WriteLn('    Expected: ', fExpectedSHA1);
        WriteLn('    Got:      ', ComputedSHA1);
        DeleteFile(TmpFileName); // удаляем битый файл
        Exit;
      end;
    end
    else
    begin
      WriteLn('  SHA1 verification skipped (no checksum provided)');
    end;

    // Подменяем итоговый файл только после успешной проверки
    if FileExists(fSaveToFileName) then
    begin
      DeleteFile(fSaveToFileName);
    end;
    if not RenameFile(TmpFileName, fSaveToFileName) then
    begin
      Msg('  Failed to save file: ' + fSaveToFileName, $0C);
      DeleteFile(TmpFileName);
      Exit;
    end;
    Result := True;
  end;

  // Читает следующую числовую компоненту версии ("1.2.3": 1, затем 2, затем 3) и сдвигает позицию p.
  // За пределами строки возвращает 0.
  function NextVersionPart(const s: string; var p: Integer): Int64;
  begin
    Result := 0;
    while (p <= Length(s)) and (s[p] in ['0'..'9']) do
    begin
      Result := Result * 10 + (Ord(s[p]) - Ord('0'));
      Inc(p);
    end;
    if (p <= Length(s)) and (s[p] = '.') then
    begin
      Inc(p);
    end
    else
    begin
      p := Length(s) + 1; // не цифра и не точка – дальше не разбираем
    end;
  end;

  // Сравнивает версии вида "1.2.3": <0 если A<B, 0 если равны ("1.0" = "1.0.0"), >0 если A>B
  function CompareVersions(const A, B: string): Integer;
  var
    pa, pb: Integer;
    va, vb: Int64;
  begin
    pa := 1;
    pb := 1;
    while (pa <= Length(A)) or (pb <= Length(B)) do
    begin
      va := NextVersionPart(A, pa);
      vb := NextVersionPart(B, pb);
      if va <> vb then
      begin
        if va < vb then
        begin
          Result := -1;
        end
        else
        begin
          Result := 1;
        end;
        Exit;
      end;
    end;
    Result := 0;
  end;

  // Из массива "releases" выбирает релиз с максимальной версией (не полагаемся на порядок в ответе API).
  // Возвращает nil, если ни у одного релиза нет поля "version".
  function FindLatestRelease(AReleases: TJsonNode): TJsonNode;
  var
    i: Integer;
    Cur, VerNode: TJsonNode;
    BestVer: string;
  begin
    Result := nil;
    BestVer := '';
    for i := 0 to AReleases.Count - 1 do
    begin
      Cur := AReleases.Child(i);
      VerNode := Cur.Find('version');
      if VerNode = nil then
      begin
        Continue;
      end;
      if (Result = nil) or (CompareVersions(VerNode.AsString, BestVer) > 0) then
      begin
        Result := Cur;
        BestVer := VerNode.AsString;
      end;
    end;
  end;

  // Извлекает имя мода из строки зависимости (пример: "? base >= 1.0" -> "base").
  // Формат Factorio:  "name >= 1.0"  обязательная
  //                   "~ name"       обязательная, не влияет на порядок загрузки
  //                   "? name"       необязательная      "(?) name" – скрытая необязательная
  //                   "! name"       несовместимость
  // Необязательные зависимости возвращаются, только если fIncludeOptional = True.
  // Для пропускаемых зависимостей возвращает пустую строку.
  function ExtractModNameFromDependency(const fDepStr: String; fIncludeOptional: Boolean): String;
  var
    s: string;
    i: Integer;
  begin
    Result := '';

    // Удаляем двойные кавычки (если есть) и обрезаем пробелы
    s := Trim(StringReplace(fDepStr, '"', '', [rfReplaceAll]));
    if s = '' then
    begin
      Exit;
    end;

    // Несовместимость – не скачиваем
    if s[1] = '!' then
    begin
      Exit;
    end;

    // Префиксы
    if Copy(s, 1, 3) = '(?)' then
    begin
      if not fIncludeOptional then
      begin
        Exit;
      end;
      s := Trim(Copy(s, 4, MaxInt));
    end
    else if s[1] = '?' then
    begin
      if not fIncludeOptional then
      begin
        Exit;
      end;
      s := Trim(Copy(s, 2, MaxInt));
    end
    else if s[1] = '~' then
    begin
      s := Trim(Copy(s, 2, MaxInt)); // обязательная зависимость
    end;

    // Имя заканчивается на первом пробеле или операторе сравнения (>=, >, <=, <, =)
    i := 1;
    while (i <= Length(s)) and not (s[i] in [' ', '<', '>', '=']) do
    begin
      Inc(i);
    end;
    Result := Copy(s, 1, i - 1);
  end;

  // Получаем название мода из его URL (https://mods.factorio.com/mod/<name>[/вкладка][?параметры])
  function ExtractModNameFromURL(const URL: string): string;
  var
    s: string;
    p: Integer;
  begin
    Result := '';
    s := Trim(URL);
    // Проверка: должен содержать /mod/
    p := Pos('/mod/', LowerCase(s));
    if p = 0 then
    begin
      Exit;
    end;
    // Берём всё после '/mod/' и обрезаем по первому '/', '?' или '#'
    // (иначе ссылки вида .../mod/name/downloads давали бы имя "downloads")
    s := Copy(s, p + 5, MaxInt);
    p := 1;
    while (p <= Length(s)) and not (s[p] in ['/', '?', '#']) do
    begin
      Inc(p);
    end;
    Result := Copy(s, 1, p - 1);
  end;

  function IsModIgnored(const AName: string): Boolean;
  var
    k: Integer;
  begin
    Result := False;
    for k := Low(IgnoredMods) to High(IgnoredMods) do
    begin
      if AName = IgnoredMods[k] then
      begin
        Result := True;
        Break;
      end;
    end;
  end;

  // Ищет мод по имени в списке PModInfo, возвращает nil если не найден
  function FindModInfo(fModInfo: TList; const AName: string): PModInfo;
  var
    k: Integer;
  begin
    Result := nil;
    for k := 0 to fModInfo.Count - 1 do
    begin
      if PModInfo(fModInfo[k])^.ModName = AName then
      begin
        Result := PModInfo(fModInfo[k]);
        Exit;
      end;
    end;
  end;

  // Разбирает массив "dependencies" из info.json (ARoot) и добавляет в fDeps имена модов,
  // которых ещё нет ни в fModInfo, ни в fDeps. Встроенные моды пропускаются.
  procedure AddDependencies(ARoot: TJsonNode; fModInfo: TList; fDeps: TStringList; fVerbose: Boolean);
  var
    DepNode: TJsonNode;
    i: Integer;
    DepName: string;
  begin
    DepNode := ARoot.Find('dependencies');
    if (DepNode = nil) or (DepNode.Kind <> nkArray) then
    begin
      Exit;
    end;
    for i := 0 to DepNode.Count - 1 do
    begin
      DepName := ExtractModNameFromDependency(DepNode.Child(i).Value, IncludeRecommended);
      if (DepName = '') or IsModIgnored(DepName) then
      begin
        Continue;
      end;
      if (FindModInfo(fModInfo, DepName) <> nil) or (fDeps.IndexOf(DepName) >= 0) then
      begin
        Continue;
      end;
      fDeps.Add(DepName);
      if fVerbose then
      begin
        WriteLn('  Added dependency: ', DepName);
      end;
    end;
  end;

  // Достаёт info.json из ZIP-файла и добавляет его зависимости в fDeps
  procedure CollectZipDependencies(const AZipFile: string; fModInfo: TList; fDeps: TStringList; fVerbose: Boolean);
  var
    S: TMemoryStream;
    J: TJsonNode;
  begin
    S := TMemoryStream.Create;
    try
      if not UnzipInStream(S, AZipFile, 'info.json') then
      begin
        WriteLn('  Warning: info.json not found in ', ExtractFileName(AZipFile));
        Exit;
      end;
      S.Position := 0;
      J := TJsonNode.Create;
      try
        try
          J.LoadFromStream(S);
        except
          WriteLn('  Warning: failed to parse info.json in ', ExtractFileName(AZipFile));
          Exit;
        end;
        AddDependencies(J, fModInfo, fDeps, fVerbose);
      finally
        J.Free;
      end;
    finally
      S.Free;
    end;
  end;

  // Процедура загрузки недостающего мода (зависимости) и добавления его в список.
  // Зависимости этого мода добавляются в список fDependencies.
  procedure DownloadMissingMod(const fModName: string; fModInfo: TList; fDependencies: TStringList);
  var
    LatestVer, ExpectedSHA1, DownloadedFile: string;
    mJSONStream: TMemoryStream;
    pMod: PModInfo;
    JSONFile, ReleasesNode, LastRelease, ShaNode: TJsonNode;
  begin
    if GetStartDir = '' then
    begin
      WriteLn('Error finding the mods folder');
      exit;
    end;

    mJSONStream := TMemoryStream.Create;
    try
      // Получаем JSON с информацией о моде
      if not DownloadToStream(JSONInfoFull + UrlEncode(fModName), mJSONStream) then
      begin
        WriteLn('  Failed to fetch mod information');
        Exit;
      end;

      mJSONStream.Position := 0;
      JSONFile := TJsonNode.Create;
      try
        try
          JSONFile.LoadFromStream(mJSONStream);
        except
          WriteLn('  Failed to parse mod information');
          Exit;
        end;
        // Ищем массив "releases"
        ReleasesNode := JSONFile.Find('releases');
        if (ReleasesNode = nil) or (ReleasesNode.Kind <> nkArray) or (ReleasesNode.Count = 0) then
        begin
          WriteLn('  No releases found');
          Exit;
        end;

        // Берём релиз с максимальной версией
        LastRelease := FindLatestRelease(ReleasesNode);
        if LastRelease = nil then
        begin
          WriteLn('  Could not determine latest version');
          Exit;
        end;
        ShaNode := LastRelease.Find('sha1');
        if ShaNode = nil then
        begin
          WriteLn('  No sha1 found');
          Exit;
        end;
        LatestVer := LastRelease.Find('version').AsString;
        ExpectedSHA1 := ShaNode.AsString;
        if LatestVer = '' then
        begin
          WriteLn('  Could not determine latest version');
          Exit;
        end;
        WriteLn('  Latest version: ', LatestVer);
      finally
        JSONFile.Free;
      end;

      // Имя файла для сохранения
      DownloadedFile := GetStartDir + fModName + '_' + LatestVer + '.zip';
      // Скачиваем сам мод (проверка ZIP и SHA1 – внутри DownloadFile)
      if not DownloadFile(ModDownloadURL + UrlEncode(fModName) + '/' + LatestVer + '.zip', DownloadedFile, ExpectedSHA1) then
      begin
        WriteLn('  Download failed');
        Exit;
      end;

      // Создаём запись о моде и добавляем в общий список
      New(pMod);
      pMod^.ModName := fModName;
      pMod^.CurrentVer := LatestVer;
      pMod^.LatestVer := LatestVer;
      pMod^.ExpectedSHA1 := ExpectedSHA1;
      pMod^.FileName := DownloadedFile;
      fModInfo.Add(pMod);

      // Теперь извлекаем info.json из скачанного архива, чтобы найти его зависимости
      CollectZipDependencies(DownloadedFile, fModInfo, fDependencies, True);
    finally
      mJSONStream.Free;
    end;
    Msg('  Successfully installed', $0A);
    WriteLn('');
  end;

var
  ZipPath, fName, fVersion, dlURL, LocalFile, DownloadedFile, PParam, DParam: string;
  GetExeName: string;
  InfoStream: TMemoryStream;
  JSONFile, DepNode, LastRelease, NameNode, VerNode, ShaNode: TJsonNode;
  AllDependencies, ModList, Attempted: TStringList;
  ModInfo: TList;
  sr: TSearchRec;
  pMod: PModInfo;
  i, VerCmp: Integer;
  Cmd: TCmdLine;
  ShowVersion, ShowHelp: Boolean;
  // флаг вывода версии, помощи
  ModFromURL: string = ''; // хранение адреса для скачивания мода
  TimeoutMs: DWORD;

begin
  GetStartDir := ExtractFilePath(ParamStr(0)); // по умолчанию папка с exe
  GetExeName := ExtractFileName(ParamStr(0));
  PParam := '';
  DParam := '';
  // Начало программы: разбор параметров командной строки
  Cmd := TCmdLine.Create;
  try
    Cmd.AddStrKey('P', '', 'path');        // ключ -P для указания папки с модами
    Cmd.AddStrKey('D', '', 'download');    // ключ -D для скачивания мода по URL
    Cmd.AddBoolKey('V', False, 'version'); // ключ -V для вывода версии
    Cmd.AddBoolKey('R', False, 'recommend'); // ключ -R для скачивания рекомендуемых модов как обязательных
    Cmd.AddBoolKey('H', False, 'help');      // ключ -H для вывода помощи
    //Cmd.RequirePaths(0, 1);
    Cmd.Parse;
    // fmu.exe -p="some path"
    if Cmd.IsValid then
    begin
      PParam := Cmd.StrKey['P'];
      DParam := Cmd.StrKey['D'];
      ShowVersion := Cmd.BoolKey['V']; //флаг версии
      IncludeRecommended := Cmd.BoolKey['R']; //Флаг рекомендованных модов
      ShowHelp := Cmd.BoolKey['H']; //показать помощь
    end
    else if ParamCount > 0 then
    begin
      WriteLn('Warning: invalid command line arguments, defaults are used. Run with /H for help.');
    end;
  finally
    Cmd.Free;
  end;

  // Если параметр -P указан, пытаемся использовать его
  if PParam <> '' then
  begin
    if DirectoryExists(PParam, False) then
    begin
      GetStartDir := PParam;
    end
    else
    begin
      WriteLn('Warning: folder not found: ', PParam, ' - the program folder is used instead');
    end; // если папка не существует, остаёмся в папке exe
  end;
  GetStartDir := IncludeTrailingPathDelimiter(GetStartDir); // добавляем разделитель в конец пути

  ModFromURL := ExtractModNameFromURL(DParam);
  if (DParam <> '') and (ModFromURL = '') then
  begin
    WriteLn('Warning: cannot get mod name from URL: ', DParam);
  end;

  writeln();
  if ShowHelp then
  begin
    Msg('FACTORIO MOD UPDATER v' + Version, $0E);
    WriteLn;
    Msg('Usage:', $0F);
    WriteLn('  ', GetExeName, ' [options]');
    WriteLn;
    Msg('Options:', $0F);
    Msg('  /P=<path>', $0B);
    WriteLn('    Path to the Factorio mods folder.');
    WriteLn('    Default: folder where ', GetExeName, ' is located.');
    Msg('  /D=<URL>', $0B);
    WriteLn('    Mod URL from mods.factorio.com.');
    Msg('  /R', $0B);
    WriteLn('    Download recommended mods (marked with ? in dependencies).');
    Msg('  /V', $0B);
    WriteLn('    Display program version.');
    Msg('  /H', $0B);
    WriteLn('    Display this help and exit.');
    WriteLn;
    Msg('Examples:', $0F);
    WriteLn('  ', GetExeName);
    WriteLn('  ', GetExeName, ' /P="C:\Games\Factorio\mods"');
    WriteLn('  ', GetExeName, ' /P="C:\Games\Factorio\mods" /R');
    WriteLn('  ', GetExeName, ' /D=https://mods.factorio.com/mod/mod-name?from=updated');
    WriteLn;
    WriteLn('Press Enter to exit...');
    ReadLn;
    Exit;
  end;
  if ShowVersion then
  begin
    Msg('F A C T O R I O   M O D   U P D A T E R   V E R S I O N   ' + Version, $0B);  // голубой
  end
  else
  begin
    Msg('F A C T O R I O   M O D   U P D A T E R', $0B);
  end;
  writeln();

  ZipPath := GetStartDir + '*.zip';
  // --- Инициализация WinInet ---
  GlobalInetSession := InternetOpen(strUserAgentDefault, INTERNET_OPEN_TYPE_PRECONFIG, nil, nil, 0);
  if GlobalInetSession = nil then
  begin
    WriteLn('Warning: Failed to initialize internet connection');
    WriteLn('Press Enter to exit...');
    ReadLn;
    Exit;
  end;
  // Таймауты, чтобы программа не зависала навсегда на оборванном соединении
  TimeoutMs := NET_TIMEOUT_MS;
  InternetSetOption(GlobalInetSession, INTERNET_OPTION_CONNECT_TIMEOUT, @TimeoutMs, SizeOf(TimeoutMs));
  InternetSetOption(GlobalInetSession, INTERNET_OPTION_SEND_TIMEOUT, @TimeoutMs, SizeOf(TimeoutMs));
  InternetSetOption(GlobalInetSession, INTERNET_OPTION_RECEIVE_TIMEOUT, @TimeoutMs, SizeOf(TimeoutMs));

  // --- Создание списков ---
  ModInfo := TList.Create;          // список всех обработанных модов (PModInfo)
  ModList := TStringList.Create;    // список имён ZIP-файлов
  AllDependencies := TStringList.Create; // список имён недостающих зависимостей
  AllDependencies.Sorted := True;
  AllDependencies.Duplicates := dupIgnore;
  Attempted := TStringList.Create;
  // зависимости, которые уже пробовали скачать (чтобы не повторять неудачи)
  Attempted.Sorted := True;
  Attempted.Duplicates := dupIgnore;
  InfoStream := TMemoryStream.Create; // поток для временного хранения info.json и JSON-ответов

  try
    try
      if ModFromURL <> '' then
      begin
        // на будущее, если мы решим добавить в ModInfo какой либо мод, или если будет обработка списков
        if FindModInfo(ModInfo, ModFromURL) = nil then
        begin
          // Скачиваем как "недостающий мод" что бы не сломать логику
          WriteLn('Downloading mod: ', ModFromURL);
          DownloadMissingMod(ModFromURL, ModInfo, AllDependencies);
        end;
      end;

      // Шаг 1: Поиск всех ZIP-файлов в рабочей папке
      if FindFirst(ZipPath, faAnyFile, sr) = 0 then
      begin
        try
          repeat
            if (sr.Attr and faDirectory) = 0 then
            begin
              ModList.Add(sr.Name);
            end;
          until FindNext(sr) <> 0;
        finally
          FindClose(sr);
        end;
      end;

      // Шаг 2: Обработка каждого найденного ZIP-файла
      for i := 0 to ModList.Count - 1 do
      begin
        InfoStream.Clear;
        LocalFile := GetStartDir + ModList[i];
        if IsValidZipFile(LocalFile) then
        begin
          // Пытаемся извлечь info.json
          if UnzipInStream(InfoStream, LocalFile, 'info.json') then
          begin
            InfoStream.Position := 0;
            JSONFile := TJsonNode.Create;
            try
              try
                JSONFile.LoadFromStream(InfoStream);
              except
                WriteLn('Warning: failed to parse info.json in ', ModList[i]);
                Continue;
              end;
              fName := '';
              fVersion := '';
              NameNode := JSONFile.Find('name');
              VerNode := JSONFile.Find('version');
              if NameNode <> nil then
              begin
                fName := NameNode.AsString;       // имя мода
              end;
              if VerNode <> nil then
              begin
                fVersion := VerNode.AsString;     // версия из локального файла
              end;
              // Без имени запрос ушёл бы на URL со списком ВСЕХ модов портала
              if (fName = '') or (fVersion = '') then
              begin
                WriteLn('Warning: no name or version in info.json of ', ModList[i]);
                Continue;
              end;

              // Проверяем, не добавлен ли уже этот мод (например, через параметр /D)
              if FindModInfo(ModInfo, fName) <> nil then
              begin
                // Мод уже есть – пропускаем
                Continue;
              end;

              New(pMod);
              pMod^.ModName := fName;
              pMod^.CurrentVer := fVersion;
              pMod^.LatestVer := '';
              pMod^.ExpectedSHA1 := '';
              pMod^.FileName := LocalFile;
              ModInfo.Add(pMod);

              // Обрабатываем зависимости из info.json
              AddDependencies(JSONFile, ModInfo, AllDependencies, False);
            finally
              JSONFile.Free;
            end;
          end
          else
          begin
            WriteLn('Warning: info.json not found in ', ModList[i]);
          end;
        end;
      end;

      // Если не найдено ни одного мода – завершаем
      if ModInfo.Count > 0 then
      begin
        Msg('Checking for updates...', $0E);
      end // жёлтый
      else
      begin
        Msg('Nothing found... Skipping', $0C); // красный
        WriteLn('Press Enter to exit...');
        ReadLn;
        Exit;
      end;
      WriteLn();

      // Шаг 3: Проверка обновлений для каждого установленного мода
      for i := 0 to ModInfo.Count - 1 do
      begin
        pMod := PModInfo(ModInfo[i]);
        Msg(pMod^.ModName + ' (current version: ' + pMod^.CurrentVer + ')', $0F); // белый

        // Запрашиваем информацию о моде с сервера
        InfoStream.Clear;
        dlURL := JSONInfoFull + UrlEncode(pMod^.ModName);
        if DownloadToStream(dlURL, InfoStream) then
        begin
          JSONFile := TJsonNode.Create;
          try
            try
              JSONFile.LoadFromStream(InfoStream);
            except
              WriteLn('  Failed to parse mod information');
              Continue;
            end;
            // Ищем массив releases и берём релиз с максимальной версией
            DepNode := JSONFile.Find('releases');
            if (DepNode <> nil) and (DepNode.Kind = nkArray) and (DepNode.Count > 0) then
            begin
              LastRelease := FindLatestRelease(DepNode);
              if LastRelease <> nil then
              begin
                pMod^.LatestVer := LastRelease.Find('version').AsString;
                ShaNode := LastRelease.Find('sha1');
                if ShaNode <> nil then
                begin
                  pMod^.ExpectedSHA1 := ShaNode.AsString;
                end;
              end;
            end;
          finally
            JSONFile.Free;
          end;

          if pMod^.LatestVer = '' then
          begin
            WriteLn('  No releases found');
          end
          else
          begin
            WriteLn('  Latest version: ', pMod^.LatestVer);
            VerCmp := CompareVersions(pMod^.LatestVer, pMod^.CurrentVer);
            if VerCmp > 0 then
            begin
              Msg('  Update available', $0E); // жёлтый
              DownloadedFile := GetStartDir + pMod^.ModName + '_' + pMod^.LatestVer + '.zip';

              // Скачиваем новую версию (проверка ZIP и SHA1 – внутри DownloadFile)
              if DownloadFile(ModDownloadURL + UrlEncode(pMod^.ModName) + '/' + pMod^.LatestVer + '.zip',
                DownloadedFile, pMod^.ExpectedSHA1) then
              begin
                // Удаляем старый файл (по реальному имени, а не по реконструированному)
                if (pMod^.FileName <> '') and not SameText(pMod^.FileName, DownloadedFile) then
                begin
                  DeleteFile(pMod^.FileName);
                end;
                pMod^.FileName := DownloadedFile;
                // У новой версии могут появиться новые зависимости
                CollectZipDependencies(DownloadedFile, ModInfo, AllDependencies, True);
              end
              else
              begin
                WriteLn('  Update failed, the old version is kept');
              end;
            end
            else if VerCmp = 0 then
            begin
              Msg('  Already up to date', $0A); // зелёный
            end
            else
            begin
              Msg('  Local version is newer than the latest release, skipping', $0E); // жёлтый
            end;
          end;
        end
        else
        begin
          Msg('Failed to fetch: ' + pMod^.ModName + '. Skipping.', $08);  // тёмно-серый
        end;
      end;

      // Шаг 4: Обработка недостающих зависимостей (рекурсивно)
      if AllDependencies.Count > 0 then
      begin
        // Удаляем те зависимости, которые уже есть в ModInfo (уже установлены)
        for i := AllDependencies.Count - 1 downto 0 do
        begin
          if FindModInfo(ModInfo, AllDependencies[i]) <> nil then
          begin
            AllDependencies.Delete(i);
          end;
        end;

        // Рекурсивно скачиваем оставшиеся зависимости
        while AllDependencies.Count > 0 do
        begin
          fName := AllDependencies[0];
          AllDependencies.Delete(0);
          if Attempted.IndexOf(fName) >= 0 then
          begin
            Continue; // уже пробовали, повторять не будем
          end;
          Attempted.Add(fName);
          WriteLn('Downloading missing dependency: ', fName);
          DownloadMissingMod(fName, ModInfo, AllDependencies);
        end;
      end;
    finally
      // Шаг 5: Чистим всё за собой
      for i := 0 to ModInfo.Count - 1 do
      begin
        Dispose(PModInfo(ModInfo[i]));
      end;
      ModList.Free;
      AllDependencies.Free;
      Attempted.Free;
      ModInfo.Free;
      InfoStream.Free;
      // Закрываем сессию WinInet (в том числе при досрочном выходе или исключении)
      InternetCloseHandle(GlobalInetSession);
      GlobalInetSession := nil;
    end;

    WriteLn('');
    Msg('All done.', $0A); // зелёный
  except
    on E: Exception do
    begin
      Msg('Fatal error: ' + E.ClassName + ': ' + E.Message, $0C); // красный
    end;
  end;
  WriteLn('Press Enter to exit...');
  ReadLn;
end.
