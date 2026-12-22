import { createContext, useContext, useEffect, useMemo, useRef, useState, type ComponentType, type ReactNode } from 'react';
import { useMutation, useQuery } from 'convex/react';
import type { DefaultFunctionArgs, FunctionReference } from 'convex/server';
import { toCanvas } from 'html-to-image';
import { ArrowUp, Check, ChevronLeft, Eraser, MessageSquareText, Undo2, X } from 'lucide-react';
import { ConvexProvider, ConvexReactClient } from 'convex/react';
import { anyApi } from 'convex/server';
import { DEFAULT_APP_HOST, Signals } from './index';

/** Something said about a request, by the agent or by the person who sent it. */
export type Message = { from: 'claude' | 'you'; text: string; at: number };

// Asking for a change from the web, as on iPhone: press ⌘⇧E (Ctrl+Shift+E elsewhere), draw on the page as it was, say
// what to change, and send. It goes to Familiar as a signal, and the list shows where each stands and answers the agent.
// Mirrors the editor in Sources/FamiliarSignals on iPhone. Style it with the --fl-* variables in style.css.

/** One request in the list, as `mine` returns it. */
export type Sent = {
  id: string; at: number; note: string; status: string; reply: string | null; messages: Message[]; aspect: number | null; image: string | null;
};
/** What goes with every call: the project's key, a name they typed, and Familiar's token for who they are. */
export type Scope = { app?: string; key?: string; from?: string; person?: string; install?: string };
const ScopeContext = createContext<Scope>({});
type Query<Args extends DefaultFunctionArgs, Result> = FunctionReference<'query', 'public', Args, Result>;
type Mutation<Args extends DefaultFunctionArgs, Result> = FunctionReference<'mutation', 'public', Args, Result>;
/** Familiar's changeRequests functions, as the editor calls them. */
export type FeedbackApi = {
  enabled: Query<Scope, boolean>;
  mine: Query<Scope, Sent[]>;
  uploadURL: Mutation<Scope, string>;
  send: Mutation<{ note: string; storageId?: string; context?: Context } & Scope, unknown>;
  answer: Mutation<{ id: string; text: string } & Scope, unknown>;
  dismiss: Mutation<{ id: string } & Scope, unknown>;
};
/** Where a request was sent from. `via` names where it was said when that isn't the editor or the list: "the contact form". */
export type Context = { screen?: string; device?: string; system?: string; platform?: string; version?: string; via?: string };
/** A dialog for the list; the app can pass its own, to match its other dialogs. */
export type ModalProps = { title: string; onClose: () => void; children: ReactNode };

/** The pen: Familiar's red, which shows on light and dark pages alike. */
const INK = '#ff2b2b';
/** One pixel of nothing, for an image the page can't copy (another site's, without CORS), so the capture still works. */
const BLANK = 'data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==';
type Stroke = [number, number][];

export function FeedbackLoop({ scope = {}, ...props }: Parameters<typeof Loop>[0] & {
  /** Sent with every call: the app's key, and who's using it. SignalsEditor fills it in from Signals.current. */
  scope?: Scope;
}) {
  return <ScopeContext.Provider value={scope}><Loop {...props} /></ScopeContext.Provider>;
}

function Loop({ api, listing, onListing, onSent, Modal = Dialog, title = 'Asks', hint = 'Press ⌘⇧E on any page to ask for a change.' }: {
  api: FeedbackApi;
  /** Whether the list is open, from the app's own menu item, and how it closes. */
  listing: boolean; onListing: (open: boolean) => void;
  /** Called once a request from the editor has gone, so the app can count it. */
  onSent?: () => void;
  Modal?: ComponentType<ModalProps>;
  /** What the list is called, and what it says before there are any. */
  title?: string; hint?: string;
}) {
  const scope = useContext(ScopeContext);
  const enabled = useQuery(api.enabled, scope);
  const [shot, setShot] = useState<{ canvas: HTMLCanvasElement; screen: string }>();
  const [sent, setSent] = useState(false);
  const capturing = useRef(false);

  useEffect(() => {
    if (!enabled) return;
    const onKey = (e: KeyboardEvent) => {
      if (!(e.metaKey || e.ctrlKey) || !e.shiftKey || e.key.toLowerCase() !== 'e' || capturing.current) return;
      e.preventDefault();
      capturing.current = true;
      const screen = here();
      void capture().then((canvas) => setShot({ canvas, screen })).catch(() => {}).finally(() => { capturing.current = false; });
    };
    addEventListener('keydown', onKey);
    return () => removeEventListener('keydown', onKey);
  }, [enabled]);

  useEffect(() => {
    if (!sent) return;
    const timer = setTimeout(() => setSent(false), 3000);
    return () => clearTimeout(timer);
  }, [sent]);

  if (!enabled) return null;
  return (
    <>
      {shot && <Editor api={api} shot={shot.canvas} screen={shot.screen} onClose={() => setShot(undefined)} onSent={() => { setShot(undefined); setSent(true); onSent?.(); }} />}
      {sent && (
        <button className="change-request-sent" role="status" data-change-request onClick={() => { setSent(false); onListing(true); }}>
          <i><Check size={12} strokeWidth={3} /></i>Sent
        </button>
      )}
      {listing && <Requests api={api} Modal={Modal} title={title} hint={hint} onClose={() => onListing(false)} />}
    </>
  );
}

/** The page you're on, like “Recipes › /recipes/soup”. */
const here = () => [document.title, location.pathname + location.search].filter(Boolean).join(' › ');
/** Where a request from this page was sent from. */
const sentFrom = (screen: string): Context => ({ screen, device: `${innerWidth}×${innerHeight} window`, system: browser(), platform: 'web' });

/** The page as it looks now: what's in the window, at up to twice its size. */
async function capture() {
  const ratio = Math.min(devicePixelRatio || 1, 2);
  // A lazy photo can draw blank in the copy the capture renders, so every image loads now, and those in the window
  // have decoded, before it's taken; then they go back to how they were.
  const lazy = [...document.images].filter((img) => img.loading === 'lazy');
  for (const img of lazy) img.loading = 'eager';
  const shown = [...document.images].filter((img) => {
    const box = img.getBoundingClientRect();
    return box.bottom > 0 && box.top < innerHeight && box.right > 0 && box.left < innerWidth;
  });
  await Promise.race([Promise.all(shown.map((img) => img.decode().catch(() => {}))), new Promise((done) => setTimeout(done, 2000))]);
  const page = await toCanvas(document.body, {
    pixelRatio: ratio,
    backgroundColor: getComputedStyle(document.body).backgroundColor,
    imagePlaceholder: BLANK,
    filter: (node) => !(node instanceof HTMLElement && 'changeRequest' in node.dataset),
  }).finally(() => { for (const img of lazy) img.loading = 'lazy'; });
  const canvas = document.createElement('canvas');
  canvas.width = Math.round(innerWidth * ratio);
  canvas.height = Math.round(innerHeight * ratio);
  canvas.getContext('2d')!.drawImage(page, scrollX * ratio, scrollY * ratio, canvas.width, canvas.height, 0, 0, canvas.width, canvas.height);
  return canvas;
}

function Editor({ api, shot, screen, onClose, onSent }: { api: FeedbackApi; shot: HTMLCanvasElement; screen: string; onClose: () => void; onSent: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const canvas = useRef<HTMLCanvasElement>(null);
  const [strokes, setStrokes] = useState<Stroke[]>([]);
  const drawing = useRef<Stroke | null>(null);
  const [note, setNote] = useState('');
  const [sending, setSending] = useState(false);
  const [problem, setProblem] = useState('');
  const scope = useContext(ScopeContext);
  const uploadURL = useMutation(api.uploadURL);
  const send = useMutation(api.send);
  const ready = note.trim().length > 0 && !sending;
  const width = 8 * (shot.width / innerWidth);

  useEffect(() => {
    const d = dialog.current;
    d?.showModal();
    // Ready to type, rather than on Cancel, where the dialog puts focus first.
    d?.querySelector('textarea')?.focus();
    return () => d?.close();
  }, []);

  // The page, then every stroke on it, at the page's own size.
  useEffect(() => {
    const c = canvas.current;
    if (!c) return;
    const g = c.getContext('2d')!;
    g.drawImage(shot, 0, 0);
    for (const stroke of strokes) line(g, stroke, width);
  }, [shot, strokes, width]);

  const point = (e: React.PointerEvent<HTMLCanvasElement>): [number, number] => {
    const box = e.currentTarget.getBoundingClientRect();
    return [(e.clientX - box.left) * (shot.width / box.width), (e.clientY - box.top) * (shot.height / box.height)];
  };

  // A stroke ends however the pointer lets go, and only once.
  const finish = () => {
    const stroke = drawing.current;
    drawing.current = null;
    if (stroke) setStrokes((s) => [...s, stroke]);
  };

  async function submit() {
    if (!ready || !canvas.current) return;
    setSending(true);
    setProblem('');
    try {
      const image = await new Promise<Blob>((resolve, reject) => canvas.current!.toBlob((b) => (b ? resolve(b) : reject(new Error())), 'image/jpeg', 0.8));
      const response = await fetch(await uploadURL(scope), { method: 'POST', headers: { 'Content-Type': 'image/jpeg' }, body: image });
      if (!response.ok) throw new Error('The screenshot didn’t upload. Try again.');
      const { storageId } = await response.json();
      await send({ ...scope, note, storageId, context: sentFrom(screen) });
      onSent();
    } catch (error) {
      setProblem(error instanceof Error && error.message ? error.message : 'That didn’t send. Try again.');
      setSending(false);
    }
  }

  return (
    <dialog ref={dialog} className="change-request" aria-label="Request a change" data-change-request
      onCancel={(e) => { e.preventDefault(); onClose(); }}>
      <div className="change-request-controls">
        <button className="change-request-icon" aria-label="Cancel" onClick={onClose}><X size={20} strokeWidth={2} /></button>
        {!strokes.length && <span className="change-request-hint">Draw to point at it</span>}
        <span className="change-request-tools">
          <button className="change-request-icon" aria-label="Undo" disabled={!strokes.length} onClick={() => setStrokes((s) => s.slice(0, -1))}><Undo2 size={20} strokeWidth={2} /></button>
          <button className="change-request-icon" aria-label="Clear" disabled={!strokes.length} onClick={() => setStrokes([])}><Eraser size={20} strokeWidth={2} /></button>
        </span>
      </div>
      <div className="change-request-page">
        <canvas ref={canvas} width={shot.width} height={shot.height}
          onPointerDown={(e) => { e.currentTarget.setPointerCapture(e.pointerId); drawing.current = [point(e)]; }}
          onPointerMove={(e) => {
            const stroke = drawing.current;
            if (!stroke) return;
            stroke.push(point(e));
            line(e.currentTarget.getContext('2d')!, stroke.slice(-2), width);
          }}
          onPointerUp={finish} onPointerCancel={finish} onLostPointerCapture={finish} />
      </div>
      <form className="change-request-compose" onSubmit={(e) => { e.preventDefault(); void submit(); }}>
        {problem && <p className="change-request-problem" role="alert">{problem}</p>}
        <div className="change-request-field">
          <textarea rows={1} placeholder="What should change?" value={note} onChange={(e) => setNote(e.target.value)}
            onKeyDown={(e) => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); void submit(); } }} />
          <button type="submit" className="change-request-send" aria-label="Send" hidden={!note.trim()} disabled={!ready}><ArrowUp size={20} strokeWidth={2.25} /></button>
        </div>
      </form>
    </dialog>
  );
}

function line(g: CanvasRenderingContext2D, points: Stroke, width: number) {
  if (!points.length) return;
  g.strokeStyle = INK;
  g.lineWidth = width;
  g.lineCap = 'round';
  g.lineJoin = 'round';
  g.beginPath();
  g.moveTo(...points[0]);
  for (const p of points.length > 1 ? points.slice(1) : points) g.lineTo(...p);
  g.stroke();
}

function browser() {
  const ua = navigator.userAgent;
  const name = /Edg\//.test(ua) ? 'Edge' : /Firefox\//.test(ua) ? 'Firefox' : /Chrome\//.test(ua) ? 'Chrome' : /Safari\//.test(ua) ? 'Safari' : 'a browser';
  const system = /Mac OS X/.test(ua) ? 'macOS' : /Windows/.test(ua) ? 'Windows' : /Android/.test(ua) ? 'Android' : /iPhone|iPad/.test(ua) ? 'iOS' : '';
  return [name, system && `on ${system}`].filter(Boolean).join(' ');
}

const LABELS: Record<string, string> = { open: 'Waiting', working: 'Working', building: 'Building', replied: 'Replied', done: 'Done', failed: 'Failed', closed: 'Closed' };
const finished = (status: string) => ['replied', 'done', 'failed', 'closed'].includes(status);

/** Your requests, those the agent is still on first; one opens to its screenshot (if it has one) and what the agent and you said. */
function Requests({ api, Modal, title, hint, onClose }: { api: FeedbackApi; Modal: ComponentType<ModalProps>; title: string; hint: string; onClose: () => void }) {
  const scope = useContext(ScopeContext);
  const sent = useQuery(api.mine, scope);
  const [open, setOpen] = useState<string>();
  const shown = sent?.find((r) => r.id === open);
  const rows = [...(sent ?? []).filter((r) => !finished(r.status)), ...(sent ?? []).filter((r) => finished(r.status))];
  return (
    <Modal title={title} onClose={onClose}>
      {shown ? <Request api={api} title={title} request={shown} onBack={() => setOpen(undefined)} /> : <>
        <h2>{title}</h2>
        {sent && !sent.length && <p className="change-request-empty">None yet. {hint}</p>}
        <ul className="change-requests">
          {rows.map((r) => (
            <li key={r.id}>
              <button onClick={() => setOpen(r.id)}>
                {r.image ? <img src={r.image} alt="" /> : <span className="change-request-blank"><MessageSquareText size={16} strokeWidth={2} /></span>}
                <span><b>{r.note}</b><Status request={r} /></span>
              </button>
            </li>
          ))}
        </ul>
      </>}
    </Modal>
  );
}

function Status({ request }: { request: Pick<Sent, 'status' | 'at'> }) {
  return <small className={`change-request-status ${request.status}`}><i />{LABELS[request.status] ?? 'Closed'} {ago(request.at)}</small>;
}

function Request({ api, title, request, onBack }: { api: FeedbackApi; title: string; request: Sent; onBack: () => void }) {
  const scope = useContext(ScopeContext);
  const answer = useMutation(api.answer);
  const dismiss = useMutation(api.dismiss);
  const answerable = request.status === 'replied' || request.status === 'failed';
  const thread = request.messages.length ? request.messages : request.reply ? [{ from: 'claude' as const, text: request.reply, at: request.at }] : [];
  return (
    <div className="change-request-detail">
      <button className="change-request-back" onClick={onBack}><ChevronLeft size={18} strokeWidth={2} />{title}</button>
      {request.image && <img src={request.image} alt="The screenshot, drawn on" />}
      <p className="change-request-note">{request.note}</p>
      <Status request={request} />
      {thread.map((m, i) => (
        <div key={i} className="change-request-message"><small>{m.from === 'claude' ? 'Agent' : 'You'}</small><p>{m.text}</p></div>
      ))}
      {answerable && (
        <Compose placeholder={request.status === 'failed' ? 'Tell the agent more to try again' : 'Answer the agent'} label="Answer"
          onSend={(text) => answer({ ...scope, id: request.id, text })} />
      )}
      <button className="change-request-remove" onClick={() => { void dismiss({ ...scope, id: request.id }); onBack(); }}>
        {finished(request.status) ? 'Remove' : 'Cancel request'}
      </button>
    </div>
  );
}

/** One growing field with the send button inside it; Enter sends, and it clears once what was written has gone. */
function Compose({ placeholder, label, onSend }: { placeholder: string; label: string; onSend: (text: string) => Promise<unknown> }) {
  const [draft, setDraft] = useState('');
  const [sending, setSending] = useState(false);
  const [problem, setProblem] = useState('');
  async function submit() {
    if (!draft.trim() || sending) return;
    setSending(true);
    setProblem('');
    try {
      await onSend(draft);
      setDraft('');
    } catch (error) {
      setProblem(error instanceof Error && error.message ? error.message : 'That didn’t send. Try again.');
    }
    setSending(false);
  }
  return (
    <form className="change-request-compose" onSubmit={(e) => { e.preventDefault(); void submit(); }}>
      {problem && <p className="change-request-problem" role="alert">{problem}</p>}
      <div className="change-request-field">
        <textarea rows={1} value={draft} aria-label={label} placeholder={placeholder} onChange={(e) => setDraft(e.target.value)}
          onKeyDown={(e) => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); void submit(); } }} />
        <button type="submit" className="change-request-send" aria-label="Send" hidden={!draft.trim()} disabled={sending}><ArrowUp size={20} strokeWidth={2.25} /></button>
      </div>
    </form>
  );
}

/** “just now”, “5 min. ago”, “yesterday”: how long ago, in the largest unit that fits. */
function ago(at: number) {
  const seconds = (at - Date.now()) / 1000;
  if (seconds > -60) return 'just now';
  const format = new Intl.RelativeTimeFormat(undefined, { numeric: 'auto', style: 'short' });
  for (const [unit, size] of [['day', 86400], ['hour', 3600], ['minute', 60]] as const) {
    if (Math.abs(seconds) >= size) return format.format(Math.round(seconds / size), unit);
  }
  return 'just now';
}

/** A plain dialog for the list, when the app doesn't pass its own. */
function Dialog({ title, onClose, children }: ModalProps) {
  const ref = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const d = ref.current;
    d?.showModal();
    // The dialog itself takes focus, not its close button, so it opens without a ring on the X.
    d?.focus();
    return () => d?.close();
  }, []);
  return (
    <dialog ref={ref} className="change-request-dialog" aria-label={title} data-change-request tabIndex={-1}
      onCancel={(e) => { e.preventDefault(); onClose(); }} onClick={(e) => { if (e.target === e.currentTarget) onClose(); }}>
      <button className="change-request-icon change-request-close" aria-label="Close dialog" onClick={onClose}><X size={20} strokeWidth={2} /></button>
      {children}
    </dialog>
  );
}

/**
 * The editor and list, sending to Familiar with the key and person `Signals.init` was given:
 *
 *   Signals.init({ key: "fpk_…" });
 *   <SignalsEditor from={user?.name} listing={open} onListing={setOpen} onSent={() => track('change_request_sent')} />
 */
export function SignalsEditor({ from, host = DEFAULT_APP_HOST, ...props }: Omit<Parameters<typeof Loop>[0], 'api'> & {
  /** Their name, when the app knows it: shown to the owner, never trusted. */
  from?: string;
  /** Familiar's Convex address. */
  host?: string;
}) {
  const signals = Signals.current;
  const client = useMemo(() => new ConvexReactClient(host), [host]);
  const [person, setPerson] = useState<string | undefined>();
  const [install, setInstall] = useState<string>();
  useEffect(() => signals?.onPerson((token) => setPerson(token ?? undefined)), [signals]);
  useEffect(() => void signals?.install().then(setInstall), [signals]);
  const scope = useMemo<Scope>(() => ({ key: signals?.projectKey, install, ...(from ? { from } : {}), ...(person ? { person } : {}) }), [signals, from, person, install]);
  // Only once this install is known, so the list never asks without it and comes back empty.
  if (!signals || !install) return null;
  return (
    <ConvexProvider client={client}>
      <FeedbackLoop api={anyApi.changeRequests as unknown as FeedbackApi} scope={scope} {...props} />
    </ConvexProvider>
  );
}
