import Foundation

/// What to do with cookie consent banners.
enum CookieBannerMode: String, CaseIterable, Identifiable {
    case off, reject, accept

    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "Leave them"
        case .reject: "Reject automatically"
        case .accept: "Accept automatically"
        }
    }
}

/// Clicks "Reject" (or "Accept") on cookie banners for you. Recognises the common consent tools
/// (OneTrust, Cookiebot, Didomi, Quantcast, Usercentrics, TrustArc, Complianz, CookieYes, Osano,
/// iubenda, Google's consent page…) and falls back to a button with a matching label, in several
/// languages, inside something that is clearly a cookie/consent banner. Runs in Dew's own script
/// world in every frame (some banners live in iframes), and never clicks Accept in Reject mode.
///
/// Runs from the start of each page, so a known tool's banner is answered as it appears and kept
/// invisible meanwhile (no flash). The hiding is lifted shortly after the click, or after a few
/// seconds if the banner couldn't be answered, so a page is never left stuck behind one.
enum CookieBanners {
    static func script(mode: CookieBannerMode) -> String? {
        guard mode != .off else { return nil }
        return """
        (() => {
          if (window.__dewCookies) return;
          window.__dewCookies = true;
          const MODE = '\(mode.rawValue)';
          const visible = (el) => el && el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden';
          const click = (el) => { if (!visible(el)) return false; el.click(); return true; };
          const pick = (selectors) => selectors.split(',').map((s) => document.querySelector(s.trim())).find(visible);

          // [reject, accept] for known consent tools.
          const known = [
            ['#onetrust-reject-all-handler, .ot-pc-refuse-all-handler', '#onetrust-accept-btn-handler'],
            ['#CybotCookiebotDialogBodyButtonDecline, #CybotCookiebotDialogBodyLevelButtonLevelOptinDeclineAll',
             '#CybotCookiebotDialogBodyLevelButtonLevelOptinAllowAll, #CybotCookiebotDialogBodyButtonAccept'],
            ['#didomi-notice-disagree-button', '#didomi-notice-agree-button'],
            ['.qc-cmp2-summary-buttons button[mode="secondary"]', '.qc-cmp2-summary-buttons button[mode="primary"]'],
            ['#truste-consent-required', '#truste-consent-button'],
            ['.cmplz-btn.cmplz-deny', '.cmplz-btn.cmplz-accept'],
            ['.cky-btn-reject', '.cky-btn-accept'],
            ['.osano-cm-denyAll', '.osano-cm-accept-all'],
            ['.iubenda-cs-reject-btn', '.iubenda-cs-accept-btn'],
            ['.fc-cta-do-not-consent', '.fc-cta-consent'],
            ['[data-cookiefirst-action="reject"]', '[data-cookiefirst-action="accept"]'],
            ['#hs-eu-decline-button', '#hs-eu-confirmation-button'],
            ['.cc-window .cc-deny', '.cc-window .cc-allow'],
            ['button[data-tid="banner-decline"]', 'button[data-tid="banner-accept"]'],
          ];

          // Known tools' banners and backdrops, invisible until answered (they stay clickable).
          const hide = document.createElement('style');
          hide.textContent = `#onetrust-consent-sdk, #onetrust-banner-sdk, .onetrust-pc-dark-filter, #CybotCookiebotDialog,
            #CybotCookiebotDialogBodyUnderlay, #didomi-host, .didomi-popup-backdrop, .qc-cmp2-container, #truste-consent-track,
            .cmplz-cookiebanner, .cky-consent-container, .cky-overlay, .osano-cm-dialog, #iubenda-cs-banner, .fc-consent-root,
            .cookiefirst-root, #hs-eu-cookie-confirmation, .cc-window, #usercentrics-root, #usercentrics-cmp-ui
            { opacity: 0 !important; transition: none !important; }`;
          document.documentElement.appendChild(hide);
          const reveal = (after) => setTimeout(() => hide.remove(), after);
          reveal(4000);

          const usercentrics = () => {
            const root = document.querySelector('#usercentrics-root, #usercentrics-cmp-ui')?.shadowRoot;
            return !!root && click(root.querySelector(MODE === 'reject' ? '[data-testid="uc-deny-all-button"]' : '[data-testid="uc-accept-all-button"]'));
          };

          const REJECT = ['reject all', 'reject all cookies', 'reject', 'reject cookies', 'no, reject cookies', 'decline all', 'decline',
            'reject additional cookies', 'reject optional cookies', 'reject non-essential cookies', 'refuse non-essential cookies',
            'decline optional cookies', 'decline non-essential cookies', 'only use essential cookies', 'use essential cookies only',
            'necessary cookies only', 'essential cookies only', 'only necessary cookies', 'only essential cookies',
            'deny all', 'deny', 'refuse all', 'refuse', 'only necessary', 'necessary only', 'only essential', 'essential only',
            'use necessary cookies only', 'allow necessary only', 'only allow essential cookies', 'continue without accepting',
            'alle ablehnen', 'ablehnen', 'nur notwendige', 'tout refuser', 'refuser', 'rifiuta tutto', 'rifiuta',
            'rechazar todo', 'rechazar', 'alles weigeren', 'weigeren', 'odrzuć wszystkie', 'odrzuć'];
          const ACCEPT = ['accept all', 'accept all cookies', 'accept', 'accept cookies', 'allow all', 'allow all cookies', 'allow cookies',
            'yes, allow cookies', 'i agree', 'agree', 'agree and close', 'i accept', 'ok', 'okay', 'got it',
            'alle akzeptieren', 'akzeptieren', 'zustimmen', 'tout accepter', 'accepter', 'accetta tutto', 'accetta',
            'aceptar todo', 'aceptar', 'alles accepteren', 'accepteren', 'akceptuj wszystkie', 'akceptuję'];
          // Banners whose only "no" is behind a preferences button (reject mode only): open it, then reject there,
          // or turn the optional cookies off and save.
          const MANAGE = ['manage or reject cookies', 'manage or reject', 'reject or manage', 'manage preferences', 'manage cookies',
            'manage cookie preferences', 'manage settings', 'manage choices', 'manage options', 'manage my preferences', 'cookie settings',
            'cookies settings', 'cookie preferences', 'privacy settings', 'preferences', 'settings', 'customise', 'customize',
            'customise cookies', 'customize cookies', 'customise settings', 'more options', 'options', 'let me choose', 'set preferences',
            'show purposes', 'manage', 'einstellungen', 'paramètres', 'personnaliser', 'impostazioni', 'personalizza', 'configuración',
            'instellingen', 'ustawienia'];
          const SAVE = ['save preferences', 'save my preferences', 'save settings', 'save my settings', 'save choices', 'save my choices',
            'save and close', 'save & close', 'save and exit', 'confirm my choices', 'confirm choices', 'confirm my preferences',
            'confirm selection', 'save selection', 'allow selection', 'accept selected', 'accept selection', 'submit preferences',
            'save', 'confirm', 'auswahl speichern', 'speichern', 'enregistrer', 'salva', 'guardar', 'opslaan', 'zapisz'];
          const norm = (s) => (s || '').replace(/\\s+/g, ' ').trim().toLowerCase().replace(/[.!]$/, '');
          // The page and every open shadow root in it: some sites build their banner inside a web component (IKEA's
          // <ikea-cookie-consent>), out of reach of an ordinary search.
          const roots = () => {
            const found = [document];
            const walk = (root) => {
              for (const el of root.querySelectorAll('*')) {
                if (el.shadowRoot) { found.push(el.shadowRoot); walk(el.shadowRoot); }
              }
            };
            walk(document);
            return found;
          };
          // Up one level, stepping out of a shadow root to the element that holds it.
          const up = (n) => n.parentElement || (n.getRootNode && n.getRootNode() instanceof ShadowRoot ? n.getRootNode().host : null);
          // Only buttons inside something that is clearly a cookie/consent banner.
          const inBanner = (el) => {
            for (let n = up(el); n && n !== document.documentElement; n = up(n)) {
              const name = ((n.id || '') + ' ' + (typeof n.className === 'string' ? n.className : '') + ' ' + n.tagName).toLowerCase();
              if (/cookie|consent|gdpr|\\bcmp\\b|privacy-banner|cc-banner/.test(name)) return true;
              const style = getComputedStyle(n);
              if ((style.position === 'fixed' || style.position === 'sticky' || n.getAttribute('role') === 'dialog')
                  && /cookie|consent|datenschutz|cookies/i.test(n.innerText || '')) return true;
            }
            return false;
          };
          const bannerButtons = () => roots()
            .flatMap((root) => [...root.querySelectorAll('button, [role="button"], a[role="button"], a, input[type="button"], input[type="submit"]')])
            .filter((b) => visible(b) && inBanner(b));
          const labelOf = (b) => norm(b.innerText || b.value || b.getAttribute('aria-label'));
          // A link that goes to another page (a cookie policy) is never "pressed": only buttons, and links that stay put.
          const staysPut = (b) => b.tagName !== 'A' || b.getAttribute('role') === 'button'
            || /^(#|javascript:|$)/i.test((b.getAttribute('href') || '').trim());
          const press = (words) => {
            const buttons = bannerButtons().filter(staysPut);
            for (const word of words) {
              const b = buttons.find((b) => labelOf(b) === word);
              if (b) { b.click(); return true; }
            }
            return false;
          };
          const generic = () => press(MODE === 'reject' ? REJECT : ACCEPT);
          // Optional cookies switched off: checked boxes and switches in the banner, except locked "necessary" ones.
          const switchOff = () => {
            for (const root of roots()) {
              for (const el of root.querySelectorAll('input[type="checkbox"], [role="switch"], [role="checkbox"]')) {
                if (!inBanner(el) || el.disabled || el.getAttribute('aria-disabled') === 'true') continue;
                const on = el.tagName === 'INPUT' ? el.checked : el.getAttribute('aria-checked') === 'true';
                if (on) el.click();
              }
            }
          };
          let preferencesOpened = 0;
          const viaPreferences = () => {
            if (MODE !== 'reject') return false;
            if (!preferencesOpened) {
              if (press(MANAGE)) preferencesOpened = Date.now();
              return false;   // give the preferences a moment to open
            }
            if (Date.now() - preferencesOpened < 400) return false;
            if (press(REJECT)) return true;
            switchOff();
            return press(SAVE);
          };

          // Keeps looking for 20 seconds from the start (not a number of tries: a busy page changes so often that
          // tries ran out before a late banner, like IKEA's, had even appeared), at most five times a second.
          const started = Date.now();
          let done = false, timer = null;
          const attempt = () => {
            timer = null;
            if (done || Date.now() - started > 20000) return;
            for (const [reject, accept] of known) {
              const button = pick(MODE === 'reject' ? reject : accept);
              // A site can relabel a tool's reject button to keep some cookies ("Allow recommended cookies only"):
              // that isn't a reject, so it's left for the preferences route, which switches everything optional off.
              if (button && MODE === 'reject' && /allow|accept|recommend|agree/i.test(button.innerText || button.value || '')) continue;
              if (button) { button.click(); done = true; break; }
            }
            if (!done && usercentrics()) done = true;
            if (!done && generic()) done = true;
            if (!done && viaPreferences()) done = true;
            if (done) { observer.disconnect(); reveal(1200); }   // after the tool has closed it
          };
          // Soon after the page changes (not after it settles, which on a busy page is late).
          const observer = new MutationObserver(() => { timer ??= setTimeout(attempt, 200); });
          observer.observe(document.documentElement, { childList: true, subtree: true });
          attempt();
          setTimeout(attempt, 1200);
          setTimeout(attempt, 3500);
          setTimeout(attempt, 8000);
          setTimeout(() => observer.disconnect(), 20000);
        })();
        """
    }
}
