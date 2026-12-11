"""The computer's in-app card fields (owner 11-12, round 3).

Shown inside the app's embedded WebView2 — never a browser. Stripe.js hosts
the card number / expiry / CVC in its own secure frames: the card never
reaches FYONA's app code or server (same guarantee as the phones' CardField).
The page carries no key and no payment: the app calls ``fyonaInit`` with the
publishable key, then ``fyonaPay(clientSecret)`` with the PaymentIntent made
when the merchant presses «pay». Results go back through ``chrome.webview.postMessage``.

Styled in the computer edition's liver glass.
"""

PAGE = r"""<!DOCTYPE html>
<html lang="ar" dir="rtl">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>FYONA card</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link href="https://fonts.googleapis.com/css2?family=Cairo:wght@500;700;800&display=swap" rel="stylesheet">
<script src="https://js.stripe.com/v3/"></script>
<style>
  html, body { margin: 0; padding: 0; background: transparent; overflow: hidden;
    font-family: 'Cairo', system-ui, sans-serif; color: #fff; }
  .wrap { padding: 2px 2px 0; }
  label { display: block; font-size: 13px; font-weight: 700; color: rgba(255,255,255,.82);
    margin: 0 4px 7px; }
  .box { background: rgba(255,255,255,.09); border: 1.3px solid rgba(255,255,255,.26);
    border-radius: 14px; padding: 15px 16px; transition: border-color .18s, background .18s, box-shadow .18s; }
  .box.StripeElement--focus { border-color: #fff; background: rgba(255,255,255,.14);
    box-shadow: 0 0 0 4px rgba(255,255,255,.10); }
  .box.StripeElement--invalid { border-color: #FFA3AF; }
  .box.StripeElement--complete { border-color: rgba(168,240,196,.85); }
  .row { display: flex; gap: 12px; margin-top: 14px; }
  .row > div { flex: 1; }
  .err { min-height: 22px; margin: 10px 4px 0; font-size: 13px; font-weight: 700; color: #FFC2CB; }
  .ltr { direction: ltr; }
</style>
</head>
<body>
<div class="wrap">
  <label id="l-number">رقم البطاقة</label>
  <div id="number" class="box ltr"></div>
  <div class="row">
    <div><label id="l-exp">تاريخ الانتهاء</label><div id="exp" class="box ltr"></div></div>
    <div><label id="l-cvc">رمز الأمان CVC</label><div id="cvc" class="box ltr"></div></div>
  </div>
  <div class="err" id="err"></div>
</div>
<script>
(function () {
  var stripe = null, number = null, secret = null, state = {};
  function post(msg) {
    try { window.chrome.webview.postMessage(msg); } catch (e) { console.log(JSON.stringify(msg)); }
  }
  function setError(text) { document.getElementById('err').textContent = text || ''; }
  window.fyonaInit = function (cfg) {
    try {
      secret = cfg.clientSecret || null;
      var lang = cfg.lang === 'en' ? 'en' : 'ar';
      if (lang === 'en') {
        document.documentElement.lang = 'en'; document.documentElement.dir = 'ltr';
      }
      if (cfg.labels) {
        document.getElementById('l-number').textContent = cfg.labels.number || '';
        document.getElementById('l-exp').textContent = cfg.labels.exp || '';
        document.getElementById('l-cvc').textContent = cfg.labels.cvc || '';
      }
      stripe = Stripe(cfg.publishableKey, { locale: lang });
      var elements = stripe.elements({
        fonts: [{ cssSrc: 'https://fonts.googleapis.com/css2?family=Cairo:wght@600&display=swap' }],
        locale: lang
      });
      var style = {
        base: { color: '#ffffff', fontFamily: 'Cairo, system-ui, sans-serif', fontSize: '17px',
                fontWeight: '600', iconColor: '#ffffff', letterSpacing: '0.6px',
                '::placeholder': { color: 'rgba(255,255,255,0.50)' } },
        invalid: { color: '#FFC2CB', iconColor: '#FFC2CB' },
        complete: { color: '#ffffff' }
      };
      number = elements.create('cardNumber', { style: style, showIcon: true, disableLink: true, placeholder: '1234 1234 1234 1234' });
      var exp = elements.create('cardExpiry', { style: style, placeholder: 'MM / YY' });
      var cvc = elements.create('cardCvc', { style: style, placeholder: 'CVC' });
      number.mount('#number'); exp.mount('#exp'); cvc.mount('#cvc');
      [['number', number], ['exp', exp], ['cvc', cvc]].forEach(function (p) {
        p[1].on('change', function (ev) {
          state[p[0]] = ev.complete;
          setError(ev.error ? ev.error.message : '');
          post({ type: 'state', complete: !!(state.number && state.exp && state.cvc) });
        });
      });
      number.on('ready', function () { post({ type: 'ready' }); });
    } catch (e) {
      post({ type: 'fatal', message: String(e && e.message || e) });
    }
  };
  window.fyonaPay = function (clientSecret) {
    if (clientSecret) secret = clientSecret;
    if (!stripe || !number || !secret) return;
    setError('');
    // The app widens the view first: a bank's 3-D Secure check opens here.
    post({ type: 'busy' });
    setTimeout(function () {
      stripe.confirmCardPayment(secret, { payment_method: { card: number } }).then(function (r) {
        if (r.error) {
          setError(r.error.message || '');
          post({ type: 'result', ok: false, message: r.error.message || '' });
        } else {
          var s = r.paymentIntent && r.paymentIntent.status;
          post({ type: 'result', ok: s === 'succeeded' || s === 'processing', status: s || '' });
        }
      }, function (e) {
        post({ type: 'result', ok: false, message: String(e && e.message || e) });
      });
    }, 380);
  };
  post({ type: 'loaded' });
})();
</script>
</body>
</html>
"""


def _csp() -> str:
    """The page's own strict policy: its one inline script by hash, Stripe.js
    and Stripe's frames/API only (Stripe's published CSP list)."""
    import base64
    import hashlib
    import re
    scripts = [m for m in re.findall(r"<script>(.*?)</script>", PAGE, flags=re.S)]
    hashes = " ".join(
        f"'sha256-{base64.b64encode(hashlib.sha256(b.encode('utf-8')).digest()).decode()}'"
        for b in scripts)
    return ("default-src 'none'; "
            f"script-src {hashes} https://js.stripe.com https://*.js.stripe.com; "
            "frame-src https://js.stripe.com https://*.js.stripe.com https://hooks.stripe.com; "
            "connect-src https://api.stripe.com https://*.stripe.com https://*.stripe.network; "
            "style-src 'unsafe-inline' https://fonts.googleapis.com; "
            "font-src https://fonts.gstatic.com; "
            "img-src https://*.stripe.com data:; "
            "base-uri 'none'; form-action 'none'; frame-ancestors 'none'")


CSP = _csp()
