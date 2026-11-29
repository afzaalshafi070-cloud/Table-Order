import { useEffect, useState } from 'react'
import { motion } from 'framer-motion'

// Full-screen restaurant intro: the uploaded logo pops in with a bouncy
// spring, a soft brand-colored ring pulses behind it, and the name fades up.
// It stays on screen for at least `minMs` and until `ready` is true, then
// fades out and calls onDone().
const EASE = [0.16, 1, 0.3, 1]

export default function BrandSplash({ logoUrl, name, ready = false, minMs = 1800, onDone }) {
  const [minElapsed, setMinElapsed] = useState(false)
  const [closing, setClosing] = useState(false)
  const [logoFailed, setLogoFailed] = useState(false)

  useEffect(() => {
    const timer = setTimeout(() => setMinElapsed(true), minMs)
    return () => clearTimeout(timer)
  }, [minMs])

  useEffect(() => {
    if (minElapsed && ready) setClosing(true)
  }, [minElapsed, ready])

  const initial = (name || 'R').trim().charAt(0).toUpperCase()
  const showLogo = !!logoUrl && !logoFailed

  return (
    <motion.div
      role="status"
      aria-label={name || 'Loading'}
      initial={{ opacity: 1 }}
      animate={{ opacity: closing ? 0 : 1 }}
      transition={{ duration: 0.5, ease: EASE }}
      onAnimationComplete={() => { if (closing) onDone?.() }}
      style={{
        position: 'fixed', inset: 0, zIndex: 9999,
        display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center',
        gap: 18, padding: 24,
        background: 'var(--surface, #fffaf2)',
        color: 'var(--ink, #4a3825)',
        pointerEvents: closing ? 'none' : 'auto',
        overflow: 'hidden',
      }}
    >
      {/* soft pulsing rings behind the logo */}
      <div style={{ position: 'relative', width: 150, height: 150, display: 'grid', placeItems: 'center' }}>
        {[0, 0.7].map(delay => (
          <motion.span
            key={delay}
            aria-hidden="true"
            initial={{ scale: 0.6, opacity: 0.5 }}
            animate={{ scale: 1.7, opacity: 0 }}
            transition={{ duration: 1.8, delay, repeat: Infinity, ease: 'easeOut' }}
            style={{
              position: 'absolute', inset: 0, borderRadius: '50%',
              border: '3px solid var(--brand-primary, #e2a13a)',
            }}
          />
        ))}

        {/* logo pops in with a spring, then floats gently */}
        <motion.div
          initial={{ scale: 0.3, rotate: -14, opacity: 0 }}
          animate={{ scale: 1, rotate: 0, opacity: 1 }}
          transition={{ type: 'spring', stiffness: 170, damping: 12, mass: 0.9 }}
          style={{ position: 'relative' }}
        >
          <motion.div
            animate={{ y: [0, -7, 0] }}
            transition={{ duration: 2.4, repeat: Infinity, ease: 'easeInOut', delay: 0.9 }}
          >
            {showLogo ? (
              <img
                src={logoUrl}
                alt={name ? `${name} logo` : ''}
                onError={() => setLogoFailed(true)}
                style={{
                  width: 130, height: 130, borderRadius: 28, objectFit: 'cover',
                  background: '#fff', boxShadow: '0 14px 40px rgba(0,0,0,.18)',
                }}
              />
            ) : (
              <div style={{
                width: 130, height: 130, borderRadius: 28, display: 'grid', placeItems: 'center',
                background: 'var(--brand-primary, #e2a13a)', color: 'var(--brand-primary-text, #201d1a)',
                fontFamily: 'var(--display)', fontWeight: 800, fontSize: 56,
                boxShadow: '0 14px 40px rgba(0,0,0,.18)',
              }}>{initial}</div>
            )}
          </motion.div>
        </motion.div>
      </div>

      {name && (
        <motion.div
          initial={{ opacity: 0, y: 12 }}
          animate={{ opacity: 1, y: 0 }}
          transition={{ delay: 0.4, duration: 0.6, ease: EASE }}
          style={{
            fontFamily: 'var(--display)', fontWeight: 800, fontSize: 'clamp(20px, 5vw, 26px)',
            letterSpacing: '-0.02em', textAlign: 'center', maxWidth: 320,
          }}
        >
          {name}
        </motion.div>
      )}

      {/* three bouncing dots while the menu / dashboard loads */}
      <div aria-hidden="true" style={{ display: 'flex', gap: 6, marginTop: 4 }}>
        {[0, 0.15, 0.3].map(delay => (
          <motion.span
            key={delay}
            initial={{ y: 0, opacity: 0.4 }}
            animate={{ y: [0, -6, 0], opacity: [0.4, 1, 0.4] }}
            transition={{ duration: 0.9, repeat: Infinity, delay, ease: 'easeInOut' }}
            style={{ width: 8, height: 8, borderRadius: '50%', background: 'var(--brand-primary, #e2a13a)' }}
          />
        ))}
      </div>
    </motion.div>
  )
}
