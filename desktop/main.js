const {
  app,
  BrowserWindow,
  dialog,
  ipcMain,
  Menu,
  nativeTheme,
  session,
  shell,
} = require('electron');
const { execFile } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const { promisify } = require('node:util');

const mac = process.platform === 'darwin';
const icon = path.join(__dirname, 'icon.png');
const run = promisify(execFile);
const titlebar = fs.readFileSync(path.join(__dirname, 'titlebar.css'), 'utf8');
app.setName('Albedo Desktop');
app.enableSandbox();
if (process.env.ALBEDO_HOME) {
  app.setPath('userData', path.resolve(process.env.ALBEDO_HOME, 'desktop'));
}

let workspace;
let opening;
let origin;
let quitting = false;

function workspacePage(address) {
  const url = URL.parse(address);
  return (
    url &&
    url.origin === origin &&
    url.pathname === '/' &&
    !url.username &&
    !url.password
  );
}

function protect(contents) {
  function keepPage(event) {
    if (event.isMainFrame && !workspacePage(event.url)) event.preventDefault();
  }
  contents.on('will-frame-navigate', keepPage);
  contents.on('will-redirect', keepPage);
  contents.setWindowOpenHandler(({ url, frameName }) => {
    const target = URL.parse(url);
    if (
      workspacePage(url) &&
      target.searchParams.has('pop') &&
      frameName.startsWith('albedo:')
    ) {
      return {
        action: 'allow',
        overrideBrowserWindowOptions: {
          titleBarStyle: 'default',
          frame: true,
          autoHideMenuBar: true,
          icon,
          webPreferences: {
            sandbox: true,
            contextIsolation: true,
            nodeIntegration: false,
            preload: undefined,
          },
        },
      };
    }
    if (
      target &&
      ['https:', 'http:'].includes(target.protocol) &&
      !target.username &&
      !target.password
    ) {
      void shell.openExternal(target.href).catch(() => {});
    }
    return { action: 'deny' };
  });
}

function windowSize() {
  try {
    const size = JSON.parse(
      fs.readFileSync(
        path.join(app.getPath('userData'), 'window.json'),
        'utf8',
      ),
    );
    if (
      Number.isInteger(size.width) &&
      Number.isInteger(size.height) &&
      size.width >= 400 &&
      size.height >= 320 &&
      size.width <= 16384 &&
      size.height <= 16384
    )
      return size;
  } catch {}
  return { width: 1240, height: 820 };
}

async function launch() {
  const { gateway } = require('./package.json');
  const { stdout } = await run(gateway, ['--print-url'], {
    timeout: 90000,
    env: { ...process.env, ALBEDO_NO_BROWSER: '1' },
  });
  if (quitting) return;
  const url = new URL(stdout.trim());
  if (
    url.protocol !== 'http:' ||
    url.username ||
    url.password ||
    url.pathname !== '/'
  )
    throw new Error('Unexpected gateway address');
  origin = url.origin;
  const size = windowSize();
  const win = new BrowserWindow({
    width: size.width,
    height: size.height,
    minWidth: 400,
    minHeight: 320,
    title: 'Albedo Desktop',
    icon,
    show: false,
    autoHideMenuBar: true,
    titleBarStyle: 'hidden',
    titleBarOverlay: mac
      ? true
      : {
          color: nativeTheme.shouldUseDarkColors ? '#241c26' : '#e6dce9',
          symbolColor: nativeTheme.shouldUseDarkColors ? '#ffffff' : '#201923',
          height: 44,
        },
    ...(mac && { trafficLightPosition: { x: 14, y: 15 } }),
    backgroundColor: nativeTheme.shouldUseDarkColors ? '#241c26' : '#f6eff8',
    webPreferences: {
      sandbox: true,
      contextIsolation: true,
      nodeIntegration: false,
      preload: path.join(__dirname, 'preload.js'),
    },
  });
  workspace = win;
  win.webContents.on('dom-ready', () => {
    if (workspacePage(win.webContents.getURL()))
      void win.webContents.insertCSS(titlebar);
  });
  // The web client puts the unread count in its workspace title.
  win.on('page-title-updated', (_event, title) => {
    const unread = /^\((\d+)\) albedo$/.exec(title);
    app.setBadgeCount(unread ? Number(unread[1]) : 0);
  });
  win.on('close', () => {
    const { width, height } = win.getNormalBounds();
    try {
      fs.writeFileSync(
        path.join(app.getPath('userData'), 'window.json'),
        JSON.stringify({ width, height, maximized: win.isMaximized() }),
      );
    } catch {}
  });
  win.on('closed', () => {
    workspace = undefined;
    app.setBadgeCount(0);
  });
  win.once('ready-to-show', () => {
    if (size.maximized === true) win.maximize();
    win.show();
  });
  try {
    await win.loadURL(url.href);
  } catch (error) {
    if (win.isDestroyed()) return;
    win.destroy();
    throw error;
  }
}

function showWorkspace() {
  if (workspace) {
    if (workspace.isMinimized()) workspace.restore();
    workspace.show();
    workspace.focus();
    return opening;
  }
  if (!opening)
    opening = launch()
      .catch(async () => {
        if (quitting) return;
        // A launch error can contain the sign-in URL. Keep it out of dialogs and logs.
        const { response } = await dialog.showMessageBox({
          type: 'error',
          message: 'Albedo could not open the workspace',
          detail:
            'Run albedo web --no-open in a terminal to check the gateway, then try again.',
          buttons: ['Try Again', 'Quit'],
          cancelId: 1,
        });
        if (response === 0) setImmediate(showWorkspace);
        else app.quit();
      })
      .finally(() => {
        opening = undefined;
      });
  return opening;
}

if (!app.requestSingleInstanceLock()) app.quit();
else {
  app.on('before-quit', () => {
    quitting = true;
  });
  app.on('second-instance', () => {
    if (app.isReady()) showWorkspace();
  });
  app.on('activate', () => {
    if (app.isReady()) showWorkspace();
  });
  app.on('web-contents-created', (_event, contents) => protect(contents));
  app.on('window-all-closed', () => {
    if (!mac && !opening) app.quit();
  });
  app.whenReady().then(() => {
    const permissions = new Set([
      'notifications',
      'clipboard-sanitized-write',
      'fullscreen',
    ]);
    session.defaultSession.setPermissionCheckHandler(
      (contents, permission, requester, details) => {
        if (!origin || URL.parse(requester)?.origin !== origin) return false;
        // Chromium also checks notifications without a document, by origin.
        if (!contents) return permission === 'notifications';
        return Boolean(
          workspacePage(contents.getURL()) &&
          details.isMainFrame &&
          permissions.has(permission),
        );
      },
    );
    session.defaultSession.setPermissionRequestHandler(
      async (contents, permission, answer, details) => {
        const trusted =
          contents &&
          workspacePage(contents.getURL()) &&
          details.isMainFrame &&
          workspacePage(details.requestingUrl);
        if (
          trusted &&
          permission === 'clipboard-read' &&
          contents.isFocused()
        ) {
          const parent = BrowserWindow.fromWebContents(contents);
          const choice = await dialog.showMessageBox(parent, {
            message: 'Allow Albedo to paste from the clipboard?',
            buttons: ['Cancel', 'Paste'],
            defaultId: 1,
            cancelId: 0,
          });
          return answer(
            choice.response === 1 &&
              !contents.isDestroyed() &&
              workspacePage(contents.getURL()),
          );
        }
        answer(Boolean(trusted && permissions.has(permission)));
      },
    );
    function fromWorkspace(event) {
      return (
        workspace &&
        event.sender === workspace.webContents &&
        event.senderFrame === event.sender.mainFrame &&
        workspacePage(event.senderFrame.url)
      );
    }
    ipcMain.on('appearance', (event, color, symbolColor) => {
      if (
        mac ||
        !fromWorkspace(event) ||
        ![color, symbolColor].every(
          (value) => typeof value === 'string' && /^#[0-9a-f]{6}$/i.test(value),
        )
      )
        return;
      workspace.setTitleBarOverlay({ color, symbolColor });
    });
    const settings = {
      label: 'Settings…',
      accelerator: 'CmdOrCtrl+,',
      async click() {
        await showWorkspace();
        workspace?.webContents.send('open-settings');
      },
    };
    Menu.setApplicationMenu(
      Menu.buildFromTemplate([
        ...(mac
          ? [
              {
                label: app.name,
                submenu: [
                  { role: 'about' },
                  { type: 'separator' },
                  settings,
                  { type: 'separator' },
                  { role: 'services' },
                  { type: 'separator' },
                  { role: 'hide' },
                  { role: 'hideOthers' },
                  { role: 'unhide' },
                  { type: 'separator' },
                  { role: 'quit' },
                ],
              },
            ]
          : []),
        {
          label: 'File',
          submenu: [
            ...(mac ? [] : [settings]),
            { role: 'close' },
            ...(mac ? [] : [{ role: 'quit' }]),
          ],
        },
        { role: 'editMenu' },
        {
          label: 'View',
          submenu: [
            { role: 'reload' },
            { type: 'separator' },
            { role: 'resetZoom' },
            { role: 'zoomIn' },
            { role: 'zoomOut' },
            { type: 'separator' },
            { role: 'togglefullscreen' },
          ],
        },
        { role: 'windowMenu' },
      ]),
    );
    showWorkspace();
  });
}
