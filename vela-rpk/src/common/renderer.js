/**
 * Vector turn arrow & mini-map canvas renderer for Xiaomi Smart Band 10 (212x520 AMOLED)
 * Supports standard Dark AMOLED and Outdoor Sunlight High-Contrast palettes.
 */

export function drawTurnArrow(ctx, dir, color, canvasSize = 72) {
  const scale = canvasSize / 72
  ctx.clearRect(0, 0, canvasSize, canvasSize)
  ctx.save()
  ctx.scale(scale, scale)

  ctx.strokeStyle = color
  ctx.fillStyle = color
  ctx.lineWidth = 7.5
  ctx.lineCap = 'round'
  ctx.lineJoin = 'round'

  ctx.beginPath()
  switch (dir) {
    case 'L':
      ctx.moveTo(46, 60)
      ctx.lineTo(46, 30)
      ctx.lineTo(18, 30)
      ctx.stroke()
      drawArrowHead(ctx, 14, 30, Math.PI)
      break

    case 'R':
      ctx.moveTo(26, 60)
      ctx.lineTo(26, 30)
      ctx.lineTo(54, 30)
      ctx.stroke()
      drawArrowHead(ctx, 58, 30, 0)
      break

    case 'SL':
      ctx.moveTo(44, 60)
      ctx.lineTo(44, 38)
      ctx.lineTo(22, 18)
      ctx.stroke()
      drawArrowHead(ctx, 19, 15, -Math.PI * 0.75)
      break

    case 'SR':
      ctx.moveTo(28, 60)
      ctx.lineTo(28, 38)
      ctx.lineTo(50, 18)
      ctx.stroke()
      drawArrowHead(ctx, 53, 15, -Math.PI * 0.25)
      break

    case 'HL':
      ctx.moveTo(48, 60)
      ctx.lineTo(48, 22)
      ctx.lineTo(18, 46)
      ctx.stroke()
      drawArrowHead(ctx, 15, 49, Math.PI * 0.75)
      break

    case 'HR':
      ctx.moveTo(24, 60)
      ctx.lineTo(24, 22)
      ctx.lineTo(54, 46)
      ctx.stroke()
      drawArrowHead(ctx, 57, 49, Math.PI * 0.25)
      break

    case 'U':
      ctx.moveTo(48, 58)
      ctx.lineTo(48, 26)
      ctx.arc(36, 26, 12, 0, Math.PI, true)
      ctx.lineTo(24, 50)
      ctx.stroke()
      drawArrowHead(ctx, 24, 56, Math.PI * 0.5)
      break

    case 'RB':
      ctx.arc(36, 34, 15, 0, Math.PI * 2)
      ctx.stroke()
      ctx.beginPath()
      ctx.moveTo(36, 62)
      ctx.lineTo(36, 49)
      ctx.stroke()
      drawArrowHead(ctx, 36, 14, -Math.PI * 0.5)
      break

    case 'F':
      ctx.moveTo(24, 60)
      ctx.lineTo(24, 14)
      ctx.stroke()
      ctx.fillRect(24, 14, 28, 18)
      break

    default:
      ctx.moveTo(36, 60)
      ctx.lineTo(36, 18)
      ctx.stroke()
      drawArrowHead(ctx, 36, 13, -Math.PI * 0.5)
      break
  }

  ctx.restore()
}

function drawArrowHead(ctx, x, y, angle) {
  const size = 12
  ctx.beginPath()
  ctx.moveTo(x, y)
  ctx.lineTo(x - size * Math.cos(angle - Math.PI / 6), y - size * Math.sin(angle - Math.PI / 6))
  ctx.lineTo(x - size * Math.cos(angle + Math.PI / 6), y - size * Math.sin(angle + Math.PI / 6))
  ctx.closePath()
  ctx.fill()
}

export function drawMiniMap(ctx, width, height, pts, turnPt, accentColor, sunlightMode = false) {
  ctx.fillStyle = sunlightMode ? '#182233' : '#0D121B'
  ctx.fillRect(0, 0, width, height)

  // Subtle dark road-grid reference
  ctx.strokeStyle = sunlightMode ? 'rgba(255, 255, 255, 0.16)' : 'rgba(255, 255, 255, 0.08)'
  ctx.lineWidth = 1
  for (let x = 24; x < width; x += 36) {
    ctx.beginPath()
    ctx.moveTo(x, 0)
    ctx.lineTo(x, height)
    ctx.stroke()
  }
  for (let y = 24; y < height; y += 36) {
    ctx.beginPath()
    ctx.moveTo(0, y)
    ctx.lineTo(width, y)
    ctx.stroke()
  }

  const sx = width / 212
  const sy = height / 230

  if (Array.isArray(pts) && pts.length >= 2) {
    // Outer glow stroke
    ctx.strokeStyle = sunlightMode ? 'rgba(255, 214, 10, 0.35)' : 'rgba(0, 229, 255, 0.28)'
    ctx.lineWidth = sunlightMode ? 17 : 14
    ctx.lineCap = 'round'
    ctx.lineJoin = 'round'
    ctx.beginPath()
    ctx.moveTo(pts[0][0] * sx, pts[0][1] * sy)
    for (let i = 1; i < pts.length; i++) {
      ctx.lineTo(pts[i][0] * sx, pts[i][1] * sy)
    }
    ctx.stroke()

    // Inner bright route polyline
    ctx.strokeStyle = accentColor
    ctx.lineWidth = sunlightMode ? 8.5 : 6.5
    ctx.beginPath()
    ctx.moveTo(pts[0][0] * sx, pts[0][1] * sy)
    for (let i = 1; i < pts.length; i++) {
      ctx.lineTo(pts[i][0] * sx, pts[i][1] * sy)
    }
    ctx.stroke()
  }

  // Next turn dot
  if (Array.isArray(turnPt) && turnPt.length === 2) {
    const tx = turnPt[0] * sx
    const ty = turnPt[1] * sy
    ctx.fillStyle = '#FFD60A'
    ctx.beginPath()
    ctx.arc(tx, ty, 7, 0, Math.PI * 2)
    ctx.fill()
  }

  // User chevron fixed at (50%, 72%) heading-up
  const ux = width * 0.5
  const uy = height * 0.72
  ctx.fillStyle = '#FFFFFF'
  ctx.strokeStyle = '#0A84FF'
  ctx.lineWidth = 2.5
  ctx.beginPath()
  ctx.moveTo(ux, uy - 13)
  ctx.lineTo(ux + 10, uy + 10)
  ctx.lineTo(ux, uy + 5)
  ctx.lineTo(ux - 10, uy + 10)
  ctx.closePath()
  ctx.fill()
  ctx.stroke()
}
