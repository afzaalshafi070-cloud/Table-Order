import { useEffect, useState } from 'react'
import { supabase } from '../supabaseClient.js'
import { getOrCreateTabSecret } from '../utils/auth.js'

const METHODS = [
  ['JAZZCASH', 'JazzCash'],
  ['EASYPAISA', 'Easypaisa'],
  ['BANK_TRANSFER', 'Bank Transfer'],
  ['RAAST', 'Raast'],
]
const input = { width: '100%', boxSizing: 'border-box', border: '1px solid var(--line)', borderRadius: 9, padding: '10px 12px', background: 'var(--paper)', color: 'var(--ink)', fontSize: 13 }

export default function PaymentMethodsManager({ session }) {
  const [rows, setRows] = useState([])
  const [form, setForm] = useState({ id: null, method_code: 'JAZZCASH', display_name: 'JazzCash', account_title: '', account_number: '', qr_url: '', instructions: '', is_enabled: true })
  const [busy, setBusy] = useState(false)
  const [message, setMessage] = useState('')
  const secret = getOrCreateTabSecret()

  const load = async () => {
    const { data, error } = await supabase.rpc('staff_list_payment_methods', { p_session_id: session.id, p_tab_secret: secret })
    if (error) throw error
    setRows(Array.isArray(data) ? data : [])
  }
  useEffect(() => { if (session?.id) load().catch(e => setMessage(e.message || 'Payment methods could not be loaded.')) }, [session?.id])

  const chooseCode = code => {
    const found = METHODS.find(x => x[0] === code)
    setForm(f => ({ ...f, method_code: code, display_name: found?.[1] || f.display_name }))
  }
  const uploadQr = async file => {
    if (!file) return
    if (!file.type.startsWith('image/')) { setMessage('Please select an image file.'); return }
    if (file.size > 5 * 1024 * 1024) { setMessage('QR image must be 5 MB or smaller.'); return }
    setBusy(true); setMessage('Uploading QR…')
    try {
      const ext = (file.name.split('.').pop() || 'png').toLowerCase().replace(/[^a-z0-9]/g, '') || 'png'
      const path = `${session.restaurant_id}/${Date.now()}-${Math.random().toString(36).slice(2, 8)}.${ext}`
      const { error } = await supabase.storage.from('payment-qr').upload(path, file, { upsert: false, contentType: file.type })
      if (error) throw error
      const { data } = supabase.storage.from('payment-qr').getPublicUrl(path)
      setForm(f => ({ ...f, qr_url: data.publicUrl }))
      setMessage('QR uploaded. Save this payment method to finish.')
    } catch (e) { setMessage(e.message || 'QR upload failed.') }
    finally { setBusy(false) }
  }
  const save = async e => {
    e?.preventDefault()
    if (!form.display_name.trim()) { setMessage('Enter a payment method name.'); return }
    if (form.is_enabled && !form.account_number.trim() && !form.qr_url.trim()) { setMessage('Add an account number or QR image before enabling this method.'); return }
    setBusy(true); setMessage('')
    try {
      const { error } = await supabase.rpc('staff_upsert_payment_method', {
        p_session_id: session.id, p_tab_secret: secret, p_id: form.id,
        p_method_code: form.method_code, p_display_name: form.display_name.trim(),
        p_account_title: form.account_title.trim(), p_account_number: form.account_number.trim(),
        p_qr_url: form.qr_url.trim(), p_instructions: form.instructions.trim(),
        p_is_enabled: !!form.is_enabled, p_sort_order: rows.length,
      })
      if (error) throw error
      setMessage('Payment method saved.')
      setForm({ id: null, method_code: 'JAZZCASH', display_name: 'JazzCash', account_title: '', account_number: '', qr_url: '', instructions: '', is_enabled: true })
      await load()
    } catch (e2) { setMessage(e2.message || 'Could not save payment method.') }
    finally { setBusy(false) }
  }
  const edit = row => setForm({ ...row })
  const remove = async id => {
    if (!window.confirm('Delete this payment method? Existing payment records keep their saved method name.')) return
    setBusy(true); setMessage('')
    try {
      const { error } = await supabase.rpc('staff_delete_payment_method', { p_session_id: session.id, p_tab_secret: secret, p_id: id })
      if (error) throw error
      await load(); setMessage('Payment method deleted.')
      if (form.id === id) setForm({ id: null, method_code: 'JAZZCASH', display_name: 'JazzCash', account_title: '', account_number: '', qr_url: '', instructions: '', is_enabled: true })
    } catch (e) { setMessage(e.message || 'Delete failed.') }
    finally { setBusy(false) }
  }

  return <div style={{ display: 'grid', gap: 12 }}>
    <div style={{ fontSize: 13, color: 'var(--text-muted)' }}>Add one or more customer payment methods. If none are enabled, customers will only see cash/COD options. Payment is never verified automatically.</div>
    {rows.map(row => <div key={row.id} style={{ border: '1px solid var(--line)', borderRadius: 11, padding: 11, display: 'flex', gap: 10, alignItems: 'center', justifyContent: 'space-between', flexWrap: 'wrap' }}>
      <div style={{ minWidth: 0, flex: 1 }}><strong>{row.display_name}</strong><div style={{ fontSize: 12, color: 'var(--text-muted)' }}>{row.account_title} · {row.account_number || 'QR only'} · {row.is_enabled ? 'Enabled' : 'Disabled'}</div></div>
      <div style={{ display: 'flex', gap: 6 }}><button type="button" disabled={busy} onClick={() => edit(row)} style={{ ...input, width: 'auto' }}>Edit</button><button type="button" disabled={busy} onClick={() => remove(row.id)} style={{ ...input, width: 'auto', color: '#b91c1c' }}>Delete</button></div>
    </div>)}
    <form onSubmit={save} style={{ border: '1px solid var(--line)', borderRadius: 12, padding: 12, display: 'grid', gap: 9 }}>
      <strong>{form.id ? 'Edit payment method' : 'Add payment method'}</strong>
      <select value={form.method_code} onChange={e => chooseCode(e.target.value)} style={input}>{!METHODS.some(x => x[0] === form.method_code) && form.method_code !== 'OTHER' && <option value={form.method_code}>{form.display_name || 'Legacy method'}</option>}{METHODS.map(([code, label]) => <option key={code} value={code}>{label}</option>)}<option value="OTHER">Other</option></select>
      <input style={input} value={form.display_name} onChange={e => setForm(f => ({ ...f, display_name: e.target.value }))} placeholder="Display name" maxLength={60} />
      <input style={input} value={form.account_title} onChange={e => setForm(f => ({ ...f, account_title: e.target.value }))} placeholder="Account title" maxLength={120} />
      <input style={input} value={form.account_number} onChange={e => setForm(f => ({ ...f, account_number: e.target.value }))} placeholder="Account number / IBAN" maxLength={60} />
      <textarea style={input} rows={2} value={form.instructions} onChange={e => setForm(f => ({ ...f, instructions: e.target.value }))} placeholder="Payment instructions" maxLength={1000} />
      {form.qr_url && <img src={form.qr_url} alt="Payment QR" style={{ width: 130, height: 130, objectFit: 'contain', border: '1px solid var(--line)', borderRadius: 8 }} />}
      <label style={{ fontSize: 13, fontWeight: 600 }}>Upload QR image (max 5 MB)<input type="file" accept="image/*" disabled={busy} onChange={e => { uploadQr(e.target.files?.[0]); e.target.value = '' }} style={{ display: 'block', marginTop: 6 }} /></label>
      <label style={{ display: 'flex', alignItems: 'center', gap: 8, fontSize: 13 }}><input type="checkbox" checked={!!form.is_enabled} onChange={e => setForm(f => ({ ...f, is_enabled: e.target.checked }))} /> Enable this method for customers</label>
      <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap' }}><button type="submit" disabled={busy} style={{ border: 0, borderRadius: 9, padding: '10px 15px', background: 'var(--brand-primary)', color: 'var(--brand-primary-text)', fontWeight: 700 }}>{busy ? 'Saving…' : form.id ? 'Update method' : 'Save method'}</button>{form.id && <button type="button" disabled={busy} onClick={() => setForm({ id: null, method_code: 'JAZZCASH', display_name: 'JazzCash', account_title: '', account_number: '', qr_url: '', instructions: '', is_enabled: true })} style={{ ...input, width: 'auto' }}>Cancel edit</button>}</div>
    </form>
    {message && <div role="status" style={{ fontSize: 13, color: 'var(--text-muted)' }}>{message}</div>}
  </div>
}
