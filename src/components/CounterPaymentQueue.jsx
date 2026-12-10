import { useCallback, useEffect, useRef, useState } from 'react'
import { supabase } from '../supabaseClient.js'
import { getOrCreateTabSecret } from '../utils/auth.js'

const card = { border: '1px solid var(--line)', borderRadius: 11, padding: 11, background: 'var(--surface)', color: 'var(--ink)', display: 'grid', gap: 7 }
export default function CounterPaymentQueue({ session, orders = [] }) {
  const [claims, setClaims] = useState([])
  const [pins, setPins] = useState({})
  const [busyId, setBusyId] = useState('')
  const [message, setMessage] = useState('')
  const ordersRef = useRef(orders)
  ordersRef.current = orders
  const deliveryOrderKey = orders.filter(o => o.fulfillment === 'delivery' && o.status !== 'cancelled').map(o => o.id).join('|')
  const secret = getOrCreateTabSecret()
  const load = useCallback(async () => {
    if (!session?.id) return
    const { data, error } = await supabase.rpc('staff_list_payment_claims', { p_session_id: session.id, p_tab_secret: secret })
    if (error) throw error
    setClaims(Array.isArray(data) ? data : [])
    const deliveryOrders = ordersRef.current.filter(o => o.fulfillment === 'delivery' && o.status !== 'cancelled')
    const pairs = await Promise.all(deliveryOrders.map(async o => {
      const { data: pin } = await supabase.rpc('staff_get_delivery_pin', { p_session_id: session.id, p_tab_secret: secret, p_order_id: o.id })
      return [o.id, pin || null]
    }))
    setPins(Object.fromEntries(pairs))
  }, [session?.id, secret, deliveryOrderKey])
  useEffect(() => {
    if (!session?.id) return
    load().catch(e => setMessage(e.message || 'Payment queue unavailable.'))
    const timer = setInterval(() => load().catch(() => {}), 7000)
    const channel = supabase.channel(`staff-payment-${session.id}`).on('postgres_changes', { event: '*', schema: 'public', table: 'order_payments' }, () => load().catch(() => {})).subscribe()
    return () => { clearInterval(timer); supabase.removeChannel(channel) }
  }, [session?.id, load])

  const review = async (claim, decision) => {
    let reason = null
    if (decision === 'REJECT') {
      reason = window.prompt('Reason payment was not received (minimum 3 characters):')
      if (reason === null) return
      if (reason.trim().length < 3) { setMessage('Please enter a clear rejection reason.'); return }
    }
    setBusyId(claim.order_id); setMessage('')
    try {
      const { data, error } = await supabase.rpc('staff_review_payment', { p_session_id: session.id, p_tab_secret: secret, p_order_id: claim.order_id, p_decision: decision, p_reason: reason })
      if (error) throw error
      if (decision === 'VERIFY' && data?.delivery_pin) setPins(p => ({ ...p, [claim.order_id]: { pin_status: 'ACTIVE', delivery_pin: data.delivery_pin } }))
      setMessage(decision === 'VERIFY' ? 'Payment verified.' : 'Payment rejected and reason recorded.')
      await load()
    } catch (e) { setMessage(e.message || 'Payment review failed.') }
    finally { setBusyId('') }
  }
  const issueCodPin = async order => {
    setBusyId(order.id); setMessage('')
    try {
      const { data, error } = await supabase.rpc('staff_issue_delivery_pin', { p_session_id: session.id, p_tab_secret: secret, p_order_id: order.id, p_regenerate: ['EXPIRED','LOCKED','NOT_RECOVERABLE'].includes(pins[order.id]?.pin_status) })
      if (error) throw error
      const { data: view, error: viewError } = await supabase.rpc('staff_get_delivery_pin', { p_session_id: session.id, p_tab_secret: secret, p_order_id: order.id })
      if (viewError) throw viewError
      setPins(p => ({ ...p, [order.id]: view || { ...data, pin_status: 'ACTIVE' } }))
      setMessage('COD delivery PIN issued. Share it with the customer only.')
    } catch (e) { setMessage(e.message || 'Could not issue delivery PIN.') }
    finally { setBusyId('') }
  }
  const claimed = claims.filter(c => c.status === 'PAYMENT_CLAIMED')
  const codOrders = orders.filter(o => o.fulfillment === 'delivery' && o.status !== 'cancelled' && /PAYMENT:\s*Cash/i.test(o.note || '') && !pins[o.id]?.delivery_pin && pins[o.id]?.pin_status !== 'USED')
  return <section style={{ margin: '12px 16px', display: 'grid', gap: 9 }}>
    <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}><strong style={{ fontSize: 15 }}>Customer payment verification</strong><span style={{ fontSize: 12, color: 'var(--text-muted)' }}>{claimed.length} waiting</span></div>
    {claimed.length === 0 && <div style={{ fontSize: 12, color: 'var(--text-muted)' }}>No online payment claims waiting.</div>}
    {claimed.map(c => <div key={c.order_id} style={card}>
      <div style={{ display: 'flex', justifyContent: 'space-between', gap: 8 }}><strong>{c.fulfillment === 'delivery' ? 'DELIVERY' : c.fulfillment === 'takeaway' ? 'TAKEAWAY' : `TABLE ${c.table_id}`}</strong><strong>PKR {Number(c.amount || 0).toFixed(0)}</strong></div>
      <div style={{ fontSize: 12 }}>{c.customer_name || 'Customer'} · {c.method_name} · {c.claim_count} claim(s)</div>
      <div style={{ fontSize: 11, color: 'var(--text-muted)' }}>Claimed: {c.claimed_at ? new Date(c.claimed_at).toLocaleString() : '—'} · Order: {String(c.order_id).slice(0, 8)}</div>
      <div style={{ display: 'flex', gap: 8 }}><button type="button" disabled={!!busyId} onClick={() => review(c, 'VERIFY')} style={{ flex: 1, border: 0, borderRadius: 8, padding: 9, background: '#166534', color: '#fff', fontWeight: 800 }}>{busyId === c.order_id ? 'Please wait…' : 'Confirm Payment'}</button><button type="button" disabled={!!busyId} onClick={() => review(c, 'REJECT')} style={{ flex: 1, border: 0, borderRadius: 8, padding: 9, background: '#b91c1c', color: '#fff', fontWeight: 800 }}>Payment Not Received</button></div>
      {pins[c.order_id]?.delivery_pin && <div style={{ fontSize: 12, fontWeight: 800 }}>Delivery PIN: {pins[c.order_id].delivery_pin}</div>}
    </div>)}
    {orders.filter(o => o.fulfillment === 'delivery' && pins[o.id]?.delivery_pin).map(o => <div key={`pin-${o.id}`} style={card}><strong>Delivery PIN · {o.customer_name || 'Customer'}</strong><div style={{ fontFamily: 'var(--mono)', fontSize: 25, letterSpacing: 5, fontWeight: 900 }}>{pins[o.id].delivery_pin}</div><div style={{ fontSize: 11, color: 'var(--text-muted)' }}>Order {String(o.id).slice(0, 8)} · {pins[o.id].pin_status}</div></div>)}
    {codOrders.map(o => <div key={o.id} style={card}><strong>COD delivery · PKR {Number(o.total || 0).toFixed(0)}</strong><div style={{ fontSize: 12 }}>{o.customer_name || 'Customer'} · {String(o.id).slice(0, 8)}</div><button type="button" disabled={!!busyId} onClick={() => issueCodPin(o)} style={{ border: 0, borderRadius: 8, padding: 9, background: 'var(--brand-primary)', color: 'var(--brand-primary-text)', fontWeight: 800 }}>{busyId === o.id ? 'Please wait…' : ['EXPIRED','LOCKED','NOT_RECOVERABLE'].includes(pins[o.id]?.pin_status) ? 'Reissue COD Delivery PIN' : 'Issue COD Delivery PIN'}</button></div>)}
    {message && <div role="status" style={{ fontSize: 12, color: 'var(--text-muted)' }}>{message}</div>}
  </section>
}
