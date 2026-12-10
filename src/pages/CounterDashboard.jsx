import { getOrCreateDeviceToken } from '../utils/device.js'
import { useCallback, useEffect, useRef, useState } from 'react'
import { motion } from 'framer-motion'
import { supabase } from '../supabaseClient.js'
import { useRealtimeOrders } from '../hooks/useRealtimeOrders.js'
import { playDingDong, unlockAudio } from '../utils/audio.js'
import LoginGate from '../components/LoginGate.jsx'
import OrderCard from '../components/OrderCard.jsx'
import CounterPaymentQueue from '../components/CounterPaymentQueue.jsx'
import EODReport from '../components/EODReport.jsx'
import LogoUploader from '../components/LogoUploader.jsx'
import MenuEditor from '../components/MenuEditor.jsx'
import CostingCenter from '../components/CostingCenter.jsx'
import QRCodes from '../components/QRCodes.jsx'
import DeliveryAreas from '../components/DeliveryAreas.jsx'
import TaxSettings from '../components/TaxSettings.jsx'
import SettingsCenter from '../components/SettingsCenter.jsx'
import BillingPanel from '../components/BillingPanel.jsx'
import PrintableTicket from '../components/PrintableTicket.jsx'
import DashboardNav, { NAV_ITEMS } from '../components/dashboard/DashboardNav.jsx'
import ShiftStats from '../components/dashboard/ShiftStats.jsx'
import ArrivalToast from '../components/dashboard/ArrivalToast.jsx'
import BrandSplash from '../components/BrandSplash.jsx'
import { locationLabel } from '../utils/locationLabel.js'
import { applyTheme, applyBrandSurface, applyColorMode } from '../utils/theme.js'
import { MENU as STARTER_MENU } from '../data/menu.js'
import { ensureAnonymousAuth, getOrCreateTabSecret, clearAnonymousAuth } from '../utils/auth.js'
import { useT } from '../i18n/useT.js'

const HEARTBEAT_MS = 15 * 1000

function tabStyle(active) {
  return {
    border: 'none',
    borderRadius: 8,
    padding: '8px 16px',
    fontSize: 13,
    fontWeight: 700,
    background: active
      ? 'var(--brand-primary)'
      : 'var(--paper-dim)',
    color: active
      ? 'var(--brand-primary-text)'
      : 'var(--ink)'
  }
}


function WhatsAppForm({ initial, onSave }) {
  const [val, setVal] = useState(initial || '')
  const [saving, setSaving] = useState(false)
  const [saved, setSaved] = useState(false)
  useEffect(() => { setVal(initial || '') }, [initial])
  const submit = async (e) => {
    e.preventDefault()
    setSaving(true)
    setSaved(false)
    await onSave(val)
    setSaving(false)
    setSaved(true)
    setTimeout(() => setSaved(false), 2000)
  }
  return (
    <form onSubmit={submit} style={{ display: 'flex', flexDirection: 'column', gap: 8 }}>
      <input
        value={val}
        onChange={e => setVal(e.target.value)}
        placeholder="e.g. 03001234567 or +923001234567"
        style={{
          border: '1px solid var(--line)', borderRadius: 8, padding: '10px 12px', fontSize: 15
        }}
      />
      <button type="submit" disabled={saving} style={{
        background: 'var(--brand-primary)', color: 'var(--brand-primary-text)',
        border: 'none', borderRadius: 8, padding: '10px 14px', fontWeight: 700, fontSize: 13,
        opacity: saving ? 0.6 : 1, cursor: 'pointer'
      }}>{saving ? 'Saving…' : saved ? '✓ Saved' : 'Save WhatsApp'}</button>
    </form>
  )
}

export default function CounterDashboard() {
  const [session, setSession] = useState(null)
  // Restaurant intro (logo) shown once each time a session becomes active
  // (after a fresh login or a silent resume).
  const [showSplash, setShowSplash] = useState(false)
  const [loginError, setLoginError] = useState(null)
  const [planInfo, setPlanInfo] = useState(null)
  const [paymentAccounts, setPaymentAccounts] = useState([])
  const [showPayPopup, setShowPayPopup] = useState(false)
  const [loginLoading, setLoginLoading] = useState(false)
  const [showEOD, setShowEOD] = useState(false)
  const [tab, setTab] = useState('orders')
  const [resuming, setResuming] = useState(true)
  // { order, type: 'kot' | 'bill' }
  const [printJob, setPrintJob] = useState(null)
  const { t } = useT()

  // ============================================================
  // PRINT KOT / BILL
  // ============================================================
  useEffect(() => {
    if (!printJob?.order) return

    const printTimer = setTimeout(() => {
      window.print()
    }, 50)

    const clear = () => {
      setPrintJob(null)
    }

    window.addEventListener('afterprint', clear)

    return () => {
      clearTimeout(printTimer)
      window.removeEventListener('afterprint', clear)
    }
  }, [printJob])

  // ============================================================
  // NEW ORDER SOUND
  // ============================================================
  const handleNewOrder = useCallback(() => {
    playDingDong()
  }, [])

  const { orders, alerts } = useRealtimeOrders(
    session?.id,
    {
      onNewOrder: handleNewOrder,
      shiftStartedAt:
        session?.shift_started_at || session?.created_at
    }
  )

  // ============================================================
  // NEW ORDER ARRIVAL TOAST
  // Fires for pending orders whose id was not seen before.
  // The first load only records ids, so old orders don't toast.
  // ============================================================
  const [arrival, setArrival] = useState(null)
  const seenOrderIdsRef = useRef(null)
  useEffect(() => {
    const ids = orders.map(o => o.id)
    if (seenOrderIdsRef.current === null) {
      seenOrderIdsRef.current = new Set(ids)
      return
    }
    const fresh = orders.find(o => !seenOrderIdsRef.current.has(o.id) && o.status === 'pending')
    seenOrderIdsRef.current = new Set(ids)
    if (fresh) {
      const where = fresh.fulfillment === 'delivery' ? 'Delivery'
        : fresh.fulfillment === 'takeaway' ? 'Takeaway'
        : locationLabel(fresh.table_id)
      setArrival({ key: `${fresh.id}-${Date.now()}`, title: 'New order', detail: where })
    }
  }, [orders])

  // ============================================================
  // LOGIN / NEW SHIFT SYSTEM
  //
  // RULES:
  // 1. Active shift + live heartbeat (another tab/device open):
  //    - Normal login BLOCKED ("already active on another device")
  //    - Silent refresh (same tab reload) ALLOWED
  //
  // 2. Active shift + stale heartbeat (browser closed a while ago):
  //    - Resume SAME session (orders stay intact)
  //    - Do NOT create a new shift
  //
  // 3. No active shift but old closed shift exists:
  //    - Create a NEW session
  //
  // 4. No previous session:
  //    - Activation code required
  // ============================================================
  const login = async (name, pin, activationCode = '') => {
    setLoginLoading(true)
    setLoginError(null)
    try {
      // Wipe any leftover identity from the previous shift (critical after Close Shift)
      try {
        await supabase.auth.signOut({ scope: 'local' })
      } catch (e) {
        console.warn('Pre-login signOut:', e)
      }
      clearAnonymousAuth()

      // Fresh anonymous session – ensureAnonymousAuth now waits until
      // the client actually has a usable session (fixes post-close-shift race)
      const user = await ensureAnonymousAuth()
      if (!user) throw new Error('Authentication required')

      // Double-check the client really has a session before RPC
      const { data: sessCheck } = await supabase.auth.getSession()
      if (!sessCheck?.session?.user) {
        // One more hard retry
        await new Promise(r => setTimeout(r, 300))
        const { data: retry } = await supabase.auth.getSession()
        if (!retry?.session?.user) throw new Error('Authentication required')
      }

      const tabSecret = getOrCreateTabSecret()

      const { data, error } = await supabase.rpc('staff_login', {
        p_restaurant_name: name,
        p_pin: pin,
        p_activation_code: activationCode,
        p_tab_secret: tabSecret,
        p_silent: false,
        p_device_token: getOrCreateDeviceToken(),
      })
      if (error) throw error
      if (!data?.ok || !data.session) {
        throw new Error(data?.code || 'LOGIN_FAILED')
      }

      const created = data.session

      // First restaurant gets the familiar starter menu; all later shifts
      // are copied server-side by staff_login.
      if (data.new_restaurant) {
        const seedRows = STARTER_MENU.flatMap((section, sIdx) =>
          section.items.map((item, iIdx) => ({
            session_id: created.id,
            category: section.category,
            name: item.name,
            price: item.price,
            sort_order: sIdx * 100 + iIdx,
          }))
        )
        const { error: seedError } = await supabase.from('menu_items').insert(seedRows)
        if (seedError) throw seedError
      }

      setSession(created)
      setShowSplash(true)
      applyTheme(created.theme || {})
      applyBrandSurface(created.theme || {})
      applyColorMode('light')
      unlockAudio()
      setPlanInfo(data.plan || null)
      setPaymentAccounts(Array.isArray(data.payment_accounts) ? data.payment_accounts : [])
      if (data.plan?.payment_due) setTab('subscription')
    } catch (err) {
      console.error('Staff login failed:', err)
      const msg = err?.message || err?.error_description || String(err) || ''
      if (msg.includes('RESTAURANT_ALREADY_ACTIVE')) {
        setLoginError(t('err_active_elsewhere'))
      } else if (msg.includes('RATE_LIMIT')) {
        setLoginError('Bahut zyada galat PIN. 10 minute baad dobara koshish karein.')
      } else if (msg.includes('INVALID_PIN') || msg.includes('Invalid PIN')) {
        setLoginError(t('err_wrong_pin'))
      } else if (msg.includes('NEW_DEVICE_RECOVERY_CODE_REQUIRED')) {
        setLoginError(t('err_new_device'))
      } else if (msg.includes('INVALID_ACTIVATION_CODE')) {
        setLoginError(t('err_bad_activation'))
      } else if (msg.includes('PLAN_SOLD_OUT') || msg.includes('PLAN_EXPIRED')) {
        setLoginError(t('err_expired'))
      } else if (msg.includes('RESTAURANT_NOT_PROVISIONED')) {
        setLoginError(t('err_not_provisioned'))
      } else if (msg.includes('Anonymous') || msg.toLowerCase().includes('sign in')) {
        setLoginError('Supabase Anonymous Sign-Ins enable nahi hain. Supabase Dashboard → Authentication → Providers mein Anonymous enable karein.')
      } else if (msg.includes('Authentication required') || msg.includes('JWT') || msg.includes('not authenticated')) {
        setLoginError(t('err_auth'))
      } else {
        // Show real error so we can diagnose if it happens again
        setLoginError(t('err_generic', { msg: msg.slice(0, 120) || 'Supabase connection/settings check karein.' }))
      }
    } finally {
      setLoginLoading(false)
    }
  }

  // ============================================================
  // AUTO LOGIN / REFRESH
  // Same tab keeps a tab secret + anonymous auth in sessionStorage.
  // A new tab gets a different anonymous identity and cannot resume.
  // ============================================================
  useEffect(() => {
    async function resumeExistingLogin() {
      const navigationEntry = window.performance?.getEntriesByType?.('navigation')?.[0]
      if (navigationEntry?.type !== 'reload') {
        setResuming(false)
        return
      }
      try {
        await ensureAnonymousAuth()
        const tabSecret = getOrCreateTabSecret()
        const { data, error } = await supabase.rpc('staff_resume', { p_tab_secret: tabSecret })
        if (!error && data?.ok && data.session) {
          setSession(data.session)
          setShowSplash(true)
          applyTheme(data.session.theme || {})
          applyBrandSurface(data.session.theme || {})
          applyColorMode('light')
          unlockAudio()
          setPlanInfo(data.plan || null)
          setPaymentAccounts(Array.isArray(data.payment_accounts) ? data.payment_accounts : [])
          if (data.plan?.payment_due) setTab('subscription')
        }
      } catch (err) {
        console.warn('Silent staff resume failed:', err)
      } finally {
        setResuming(false)
      }
    }
    resumeExistingLogin()
  }, [])

  // ============================================================
  // LIVE SHIFT HEARTBEAT
  //
  // A Chrome tab closing cannot be trusted to complete an async
  // Supabase update. Instead the active tab renews a short lease.
  // If the browser is closed/crashes, the lease stops and another
  // login can reclaim the stale shift after SESSION_LEASE_MS.
  // ============================================================
  useEffect(() => {
    if (!session?.id) return undefined

    const beat = async () => {
      const { data } = await supabase.rpc('staff_heartbeat', {
        p_session_id: session.id,
        p_tab_secret: getOrCreateTabSecret(),
      })
      if (data !== true) {
        setSession(null)
      }
    }

    beat()
    const timer = window.setInterval(beat, HEARTBEAT_MS)

    return () => window.clearInterval(timer)
  }, [session?.id])

  // ============================================================
  // LOGO / THEME
  // ============================================================
  const saveWhatsApp = async (raw) => {
    const cleaned = String(raw || '').trim()
    let base = session.theme || {}
    if (typeof base === 'string') {
      try { base = JSON.parse(base) } catch { base = {} }
    }
    const nextTheme = { ...base, whatsapp: cleaned || null }
    const { error } = await supabase.from('sessions').update({ theme: nextTheme }).eq('id', session.id)
    if (error) {
      alert('WhatsApp save nahi ho saka: ' + (error.message || ''))
      return
    }
    setSession(prev => ({ ...prev, theme: nextTheme, whatsapp: cleaned || null }))
  }

  const handleLogoApplied = (logo_url, theme) => {
    setSession(prev => ({
      ...prev,
      logo_url,
      theme
    }))

    applyTheme(theme)
    applyBrandSurface(theme)
  }

  // ============================================================
  // CLOSE CURRENT SHIFT
  //
  // IMPORTANT:
  // Current session becomes CLOSED.
  // It is NOT deleted.
  // Next login creates a NEW session.
  // ============================================================
  const closeShift = async () => {
    if (!session?.id) return

    const sessionId = session.id
    const tabSecret = getOrCreateTabSecret()

    try {
      // Close via security-definer RPC.
      // Direct sessions UPDATE is blocked by RLS: is_staff_for_session()
      // requires is_active=true, so setting is_active=false always failed
      // silently and the shift stayed open on the server.
      let closed = false
      try {
        const { data, error } = await supabase.rpc('staff_close_shift', {
          p_session_id: sessionId,
          p_tab_secret: tabSecret,
        })
        if (error) throw error
        closed = Boolean(data?.ok)
      } catch (rpcErr) {
        console.warn('staff_close_shift RPC failed, trying fallback:', rpcErr)
        try {
          await supabase
            .from('sessions')
            .update({ is_active: false, closed_at: new Date().toISOString() })
            .eq('id', sessionId)
        } catch {}
        try {
          await supabase.rpc('staff_logout', {
            p_session_id: sessionId,
            p_tab_secret: tabSecret,
          })
          closed = true
        } catch (e) {
          console.warn('Fallback logout failed:', e)
        }
      }

      if (!closed) {
        setLoginError('Shift close nahi ho saki. Supabase SQL Editor me FIX_CLOSE_SHIFT.sql run karein, phir dobara try karein.')
        return
      }

      clearAnonymousAuth()
      try {
        await supabase.auth.signOut({ scope: 'local' })
      } catch (e) {
        console.warn('SignOut failed:', e)
      }

      await new Promise(resolve => setTimeout(resolve, 300))

      setShowEOD(false)
      setLoginError(null)
      setSession(null)
    } catch (err) {
      console.error('Close shift error:', err)
      setLoginError('Shift close mein error: ' + (err?.message || 'Unknown'))
    }
  }

  // ============================================================
  // LOGOUT
  // ============================================================
  const logout = async () => {
    if (session?.id) {
      try {
        await supabase.rpc('staff_logout', { p_session_id: session.id, p_tab_secret: getOrCreateTabSecret() })
      } catch {}
    }
    clearAnonymousAuth()
    try {
      await supabase.auth.signOut({ scope: 'local' })
    } catch {}
    setLoginError(null)
    setSession(null)
  }

  // ============================================================
  // ACCEPT ORDER
  // ============================================================
  const acceptOrder = async (order, minutes) => {
    const m = parseInt(minutes, 10)
    const hasTimer = Number.isFinite(m) && m > 0
    const { error } = await supabase
      .from('orders')
      .update({
        status: 'cooking',
        prep_minutes: hasTimer ? m : null,
        prep_ready_at: hasTimer ? new Date(Date.now() + m * 60000).toISOString() : null,
      })
      .eq('id', order.id)
    if (error) alert('Order accept nahi ho saka: ' + error.message)
  }

  // ============================================================
  // BILLING CLOSED (Served -> Paid)
  // ============================================================
  const markPaid = async order => {
    const { error } = await supabase
      .from('orders')
      .update({ paid_at: new Date().toISOString() })
      .eq('id', order.id)
    if (error) alert('Paid mark nahi ho saka: ' + error.message)
  }

  // ============================================================
  // SERVE ORDER
  // ============================================================
  const serveOrder = async order => {
    await supabase
      .from('orders')
      .update({
        status: 'served'
      })
      .eq('id', order.id)
  }

  // ============================================================
  // RESOLVE TABLE ALERT
  // ============================================================
  const resolveTableAlerts = async tableId => {
    if (!session?.id) return

    await supabase
      .from('alerts')
      .update({
        resolved: true
      })
      .eq('session_id', session.id)
      .eq('table_id', tableId)
  }

  // ============================================================
  // TAX SETTINGS
  // ============================================================
  const updateTaxSettings = async (
    taxPercent,
    taxLabel
  ) => {
    if (!session?.id) return

    const {
      error
    } = await supabase
      .from('sessions')
      .update({
        tax_percent: taxPercent,
        tax_label: taxLabel
      })
      .eq('id', session.id)

    if (error) {
      setLoginError(
        'Tax settings save nahi ho sakin.'
      )
      return
    }

    setSession(prev => ({
      ...prev,
      tax_percent: taxPercent,
      tax_label: taxLabel
    }))
  }

  // ============================================================
  // LOADING SCREEN
  // ============================================================
  if (resuming) {
    return (
      <div
        className="screen"
        style={{
          alignItems: 'center',
          justifyContent: 'center'
        }}
      />
    )
  }

  // ============================================================
  // LOGIN SCREEN
  // ============================================================
  if (!session) {
    return (
      <LoginGate
        onSubmit={login}
        error={loginError}
        loading={loginLoading}
      />
    )
  }

  // ============================================================
  // ACTIVE ORDERS
  // ============================================================
  const activeOrders = orders.filter(
    order =>
      !(order.status === 'served' && order.paid_at) &&
      order.status !== 'cancelled'
  )

  // ============================================================
  // ALERTS BY TABLE
  // ============================================================
  const alertsByTable = alerts.reduce(
    (map, alert) => {
      map[alert.table_id] =
        map[alert.table_id] || {}

      map[alert.table_id][alert.type] = true

      return map
    },
    {}
  )

  // ============================================================
  // MAIN DASHBOARD
  // ============================================================
  return (
    <>
    {showSplash && (
      <BrandSplash
        logoUrl={session.logo_url}
        name={session.restaurant_name}
        ready
        onDone={() => setShowSplash(false)}
      />
    )}
    <div className="screen dash-root" onPointerDown={unlockAudio}>
      <DashboardNav
        active={tab}
        onSelect={setTab}
        restaurantName={session.restaurant_name}
        logoUrl={session.logo_url}
      />
      <ArrivalToast arrival={arrival} onDone={() => setArrival(null)} />
      <div className="dash-main">

      {planInfo?.payment_due && (
        <div style={{
          margin: '10px 12px', padding: '12px 14px', borderRadius: 12,
          background: '#fef2f2', border: '2px solid #fca5a5', color: '#991b1b'
        }}>
          <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: 8, flexWrap: 'wrap' }}>
            <strong>{t('dash_overdue')}</strong>
            <button type="button" onClick={() => { setShowPayPopup(false); setTab('subscription') }} style={{
              background: '#dc2626', color: '#fff', border: 'none', borderRadius: 8, padding: '6px 12px', fontWeight: 700
            }}>{t('dash_renew')}</button>
          </div>
          {planInfo.grace_ends_at && (
            <div style={{ fontSize: 12, marginTop: 6 }}>
              {t('dash_grace', { date: new Date(planInfo.grace_ends_at).toLocaleString() })}
            </div>
          )}
        </div>
      )}

      {/* ======================================================
          HEADER — neutral title bar; navigation lives in the sidebar / bottom bar
      ====================================================== */}
      <header className="dash-header">
        <div>
          <div className="dash-header__title">
            {NAV_ITEMS.find(i => i.id === tab) ? t(NAV_ITEMS.find(i => i.id === tab).labelKey) : t('dash_title_default')}
          </div>
          <div className="dash-header__sub">{session.restaurant_name} · {t('dash_counter')}</div>
        </div>
      </header>

      {/* ======================================================
          LOGO UPLOAD
      ====================================================== */}
      {!session.logo_url && (
        <div style={{ padding: 16 }}>
          <LogoUploader
            sessionId={session.id}
            onApplied={handleLogoApplied}
          />
        </div>
      )}

      {/* ======================================================
          MENU
      ====================================================== */}
      {tab === 'menu' ? (

        <MenuEditor
          sessionId={session.id}
        />

      ) : tab === 'costing' ? (

        <CostingCenter sessionId={session.id} />

      ) : tab === 'qr' ? (

        <QRCodes
          restaurantId={session.restaurant_id}
          qrSecret={session.qr_secret}
          restaurantName={session.restaurant_name}
          logoUrl={session.logo_url}
          sessionId={session.id}
          theme={session.theme || {}}
        />


      ) : tab === 'subscription' ? (

        <BillingPanel
          planInfo={planInfo}
          paymentAccounts={paymentAccounts}
          restaurantName={session?.restaurant_name}
          session={session}
          onPlanRefresh={async () => {
            try {
              const secret = getOrCreateTabSecret()
              const { data } = await supabase.rpc('staff_resume', { p_tab_secret: secret })
              if (data?.plan) setPlanInfo(data.plan)
              if (Array.isArray(data?.payment_accounts)) setPaymentAccounts(data.payment_accounts)
            } catch {}
          }}
        />

      ) : tab === 'settings' ? (

        <SettingsCenter
          session={session}
          setSession={setSession}
          onLogoApplied={handleLogoApplied}
          updateTaxSettings={updateTaxSettings}
          planInfo={planInfo}
          paymentAccounts={paymentAccounts}
          onPlanRefresh={async () => {
            try {
              const secret = getOrCreateTabSecret()
              const { data } = await supabase.rpc('staff_resume', { p_tab_secret: secret })
              if (data?.plan) setPlanInfo(data.plan)
              if (Array.isArray(data?.payment_accounts)) setPaymentAccounts(data.payment_accounts)
            } catch {}
          }}
          onCloseShift={() => setShowEOD(true)}
          onLogout={logout}
        />

      ) : (

        // ====================================================
        // ORDERS
        // ====================================================
        <>
        <CounterPaymentQueue session={session} orders={activeOrders} />
        <ShiftStats orders={orders} />
        <div
          className="order-grid"
          style={{
            padding: 16,
            overflowY: 'auto'
          }}
        >

          {activeOrders.length === 0 && (
            <div
              style={{
                gridColumn: '1 / -1',
                textAlign: 'center',
                color: 'var(--text-muted)',
                padding: '40px 0'
              }}
            >
              {t('dash_empty')}
            </div>
          )}

          {activeOrders.map(order => (

            <motion.div
              key={order.id}
              className="dash-order-wrap"
              initial={{ opacity: 0, y: -16, scale: 0.98 }}
              animate={{ opacity: 1, y: 0, scale: 1 }}
              transition={{ type: 'spring', stiffness: 380, damping: 30 }}
              whileHover={{ y: -2 }}
            >
            <OrderCard
              order={order}
              hasWaterAlert={
                !!alertsByTable[
                  order.table_id
                ]?.water
              }
              hasWaiterAlert={
                !!alertsByTable[
                  order.table_id
                ]?.waiter
              }
              hasBillAlert={
                !!alertsByTable[
                  order.table_id
                ]?.bill
              }
              onAccept={acceptOrder}
              onServe={serveOrder}
              onMarkPaid={markPaid}
              onResolveAlert={
                resolveTableAlerts
              }
              onPrint={(order, type = 'kot') => setPrintJob({ order, type })}
            />
            </motion.div>

          ))}

        </div>
        </>
      )}

      {/* ======================================================
          PRINTABLE KOT / BILL
      ====================================================== */}
      <PrintableTicket
        order={printJob?.order}
        ticketType={printJob?.type || 'kot'}
        restaurantName={
          session.restaurant_name
        }
        ntnNumber={(typeof session.theme === 'string' ? (() => { try { return JSON.parse(session.theme) } catch { return {} } })() : (session.theme || {})).ntn_number}
        strnNumber={(typeof session.theme === 'string' ? (() => { try { return JSON.parse(session.theme) } catch { return {} } })() : (session.theme || {})).strn_number}
      />

      {/* ======================================================
          END OF DAY / CLOSE SHIFT
      ====================================================== */}
      {showEOD && (
        <EODReport
          restaurantName={
            session.restaurant_name
          }
          orders={orders}
          sessionOpenedAt={
            session.shift_started_at ||
            session.created_at
          }
          onClose={() =>
            setShowEOD(false)
          }
          onCloseShift={closeShift}
        />
      )}

      {/* ======================================================
          RESPONSIVE ORDER GRID
      ====================================================== */}
      <style>{`
        .order-grid {
          display: grid;
          grid-template-columns: repeat(2, 1fr);
          gap: 12px;
          align-content: start;
        }

        @media (min-width: 900px) {
          .order-grid {
            grid-template-columns: repeat(3, 1fr);
          }
        }

        @media (max-width: 600px) {
          .order-grid {
            grid-template-columns: 1fr;
          }
        }
      `}</style>

      </div>
    </div>
    </>
  )
}
