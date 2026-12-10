import { useCallback, useEffect, useState } from 'react'
import { supabase } from '../supabaseClient.js'

const box = { marginTop: 10, padding: 11, borderRadius: 11, border: '1px solid var(--border, var(--line))', background: 'var(--brand-soft)', color: 'var(--ink)' }
export default function CustomerPaymentPanel({ sessionId, tableId, order, whatsapp }) {
  const [payment, setPayment] = useState(null)
  const [deliveryPin, setDeliveryPin] = useState(null)
  const [busy, setBusy] = useState(false)
  const [message, setMessage] = useState('')
  const load = useCallback(async () => {
    if (!sessionId || !order?.id) return
    const [{ data: p }, { data: d }] = await Promise.all([
      supabase.rpc('customer_get_payment_status', { p_session_id: sessionId, p_table_id: tableId, p_order_id: order.id }),
      (order.fulfillment === 'delivery' || String(order.table_id || '').toLowerCase().startsWith('delivery'))
        ? supabase.rpc('customer_get_delivery_pin', { p_session_id: sessionId, p_table_id: tableId, p_order_id: order.id })
        : Promise.resolve({ data: null }),
    ])
    if (p?.ok) setPayment(p)
    if (d?.ok) setDeliveryPin(d)
  }, [sessionId, tableId, order?.id, order?.fulfillment, order?.table_id])
  useEffect(() => {
    load().catch(() => {})
    const timer = setInterval(() => load().catch(() => {}), 5000)
    return () => clearInterval(timer)
  }, [load, order.id])

  const claim = async () => {
    setBusy(true); setMessage('')
    try {
      const { data, error } = await supabase.rpc('customer_submit_payment_claim', { p_session_id: sessionId, p_table_id: tableId, p_order_id: order.id })
      if (error) throw error
      if (data?.ok) { setMessage('Your payment claim has been sent. The restaurant will verify it.'); await load() }
    } catch (e) { setMessage(e.message || 'Payment claim could not be sent. Please try again.') }
    finally { setBusy(false) }
  }

  const retryPayment = async () => {
    if (!payment?.payment_method_id) { setMessage('Please contact the restaurant to restart this payment.'); return }
    setBusy(true); setMessage('')
    try {
      const { error } = await supabase.rpc('customer_begin_online_payment', { p_session_id: sessionId, p_table_id: tableId, p_order_id: order.id, p_method_id: payment.payment_method_id })
      if (error) throw error
      await load()
      setMessage('Payment attempt restarted. Complete the transfer, then submit your claim.')
    } catch (e) { setMessage(e.message || 'Could not restart payment.') }
    finally { setBusy(false) }
  }
  const wa = String(whatsapp || '').replace(/\D/g, '').replace(/^0/, '92')
  const status = payment?.status || 'NONE'
  const showPayment = status !== 'NONE'
  const isDelivery = order.fulfillment === 'delivery' || String(order.table_id || '').toLowerCase().startsWith('delivery')
  const pinActive = deliveryPin?.pin_status === 'ACTIVE' && deliveryPin?.delivery_pin
  if (!showPayment && !isDelivery) return null
  return <div style={box}>
    {showPayment && <>
      <div style={{ fontWeight: 800, fontSize: 13 }}>Payment: {status.replaceAll('_', ' ')}</div>
      {payment.method_name && <div style={{ fontSize: 12, marginTop: 3 }}>{payment.method_name} · PKR {Number(payment.amount || order.total || 0).toFixed(0)}</div>}
      {status === 'PAYMENT_PENDING' && <><p style={{ fontSize: 12, margin: '8px 0' }}>After sending the payment to the restaurant, confirm below. This only sends a claim. Staff must verify the transaction.</p><button type="button" disabled={busy} onClick={claim} style={{ width: '100%', border: 0, borderRadius: 8, padding: 10, background: 'var(--brand-primary)', color: 'var(--brand-primary-text)', fontWeight: 800 }}>{busy ? 'Sending…' : "I've Completed Payment"}</button></>}
      {status === 'PAYMENT_CLAIMED' && <div style={{ fontSize: 12, marginTop: 6 }}>Your claim has been received. Waiting for restaurant verification.</div>}
      {status === 'REJECTED' && <><div style={{ fontSize: 12, marginTop: 6, color: '#b91c1c' }}>Payment was not confirmed. {payment.rejection_reason || 'Please contact the restaurant.'}</div><button type="button" disabled={busy} onClick={retryPayment} style={{ width: '100%', marginTop: 8, border: '1px solid var(--line)', borderRadius: 8, padding: 9, background: 'var(--paper)', color: 'var(--ink)', fontWeight: 800 }}>Retry Payment</button></>}
      {status === 'VERIFIED' && <div style={{ fontSize: 12, marginTop: 6, color: '#166534', fontWeight: 700 }}>Payment verified by the restaurant.</div>}
      {(status === 'PAYMENT_PENDING' || status === 'REJECTED') && (wa ? <a href={`https://wa.me/${wa}?text=${encodeURIComponent(`Hello, I need help with payment for order ${order.id}.`)}`} target="_blank" rel="noreferrer" style={{ display: 'block', marginTop: 9, textAlign: 'center', border: '1px solid #dc2626', borderRadius: 8, padding: 9, color: '#b91c1c', fontSize: 12, fontWeight: 800, textDecoration: 'none' }}>Having Trouble With Payment? · WhatsApp</a> : <div style={{ marginTop: 9, padding: 9, border: '1px solid #dc2626', borderRadius: 8, color: '#b91c1c', fontSize: 12 }}>Having Trouble With Payment? Please contact restaurant staff. WhatsApp support number is not configured.</div>)}
    </>}
    {isDelivery && <div style={{ marginTop: showPayment ? 12 : 0, paddingTop: showPayment ? 10 : 0, borderTop: showPayment ? '1px solid var(--line)' : 0 }}>
      <div style={{ fontWeight: 800, fontSize: 13 }}>Delivery verification</div>
      {pinActive ? <><div style={{ fontSize: 12, marginTop: 5 }}>Share this PIN with the rider after receiving your order.</div><div style={{ fontFamily: 'var(--mono)', fontSize: 30, letterSpacing: 7, fontWeight: 900, textAlign: 'center', padding: 10, background: 'var(--paper)', borderRadius: 9, marginTop: 8 }}>{deliveryPin.delivery_pin}</div><div style={{ fontSize: 11, textAlign: 'center', marginTop: 4 }}>Expires: {new Date(deliveryPin.expires_at).toLocaleString()}</div></> : <div style={{ fontSize: 12, marginTop: 5 }}>{deliveryPin?.pin_status === 'USED' ? 'Delivery PIN has been used.' : deliveryPin?.pin_status === 'EXPIRED' ? 'PIN expired. Please contact the restaurant.' : 'Your delivery PIN will appear here when the restaurant issues it.'}</div>}
    </div>}
    {message && <div role="status" style={{ fontSize: 12, marginTop: 8 }}>{message}</div>}
  </div>
}
