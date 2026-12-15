defmodule UniversalProxyWeb.Components.Icons do
  @moduledoc "Inline SVG icons used across the UI."

  use Phoenix.Component

  attr(:name, :atom, required: true)
  attr(:size, :integer, default: 20)
  attr(:stroke, :float, default: 1.6)
  attr(:class, :string, default: nil)

  def icon(assigns) do
    ~H"""
    <svg
      width={@size}
      height={@size}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width={@stroke}
      stroke-linecap="round"
      stroke-linejoin="round"
      class={@class}
    >
      {paths(@name)}
    </svg>
    """
  end

  defp paths(:plug) do
    assigns = %{}

    ~H"""
    <path d="M9 2v4M15 2v4M6 9V6h12v3a6 6 0 0 1-12 0zM12 15v7" />
    """
  end

  defp paths(:refresh) do
    assigns = %{}

    ~H"""
    <path d="M21 12a9 9 0 1 1-3-6.7L21 8" />
    <path d="M21 3v5h-5" />
    """
  end

  defp paths(:check) do
    assigns = %{}

    ~H"""
    <path d="M5 12l5 5 9-11" />
    """
  end

  defp paths(:package) do
    assigns = %{}

    ~H"""
    <path d="M11 21.7a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16V8a2 2 0 0 0-1-1.7l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.7z" />
    <path d="M12 22V12M3.3 7l7.7 4.7a2 2 0 0 0 2 0L20.7 7M7.5 4.3l9 5.1" />
    """
  end

  defp paths(:clock) do
    assigns = %{}

    ~H"""
    <circle cx="12" cy="12" r="9" />
    <path d="M12 7v5l3 2" />
    """
  end

  defp paths(:x) do
    assigns = %{}

    ~H"""
    <path d="M18 6L6 18M6 6l12 12" />
    """
  end

  defp paths(:settings) do
    assigns = %{}

    ~H"""
    <circle cx="12" cy="12" r="3" />
    <path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 0 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 0 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 0 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 0 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z" />
    """
  end

  defp paths(:download) do
    assigns = %{}

    ~H"""
    <path d="M12 4v12M7 11l5 5 5-5M4 20h16" />
    """
  end

  defp paths(:logs) do
    assigns = %{}

    ~H"""
    <path d="M4 4h14l2 2v14H4z" />
    <path d="M8 10h8M8 14h8M8 18h5" />
    """
  end

  defp paths(:lock) do
    assigns = %{}

    ~H"""
    <rect x="4" y="11" width="16" height="10" rx="2" />
    <path d="M8 11V7a4 4 0 0 1 8 0v4" />
    """
  end

  defp paths(:info) do
    assigns = %{}

    ~H"""
    <circle cx="12" cy="12" r="10" />
    <path d="M12 16v-4M12 8h.01" />
    """
  end

  defp paths(:alert) do
    assigns = %{}

    ~H"""
    <circle cx="12" cy="12" r="10" />
    <path d="M12 8v4M12 16h.01" />
    """
  end

  defp paths(:play) do
    assigns = %{}

    ~H"""
    <path d="M6 4l14 8-14 8V4z" />
    """
  end

  defp paths(:pause) do
    assigns = %{}

    ~H"""
    <rect x="6" y="4" width="4" height="16" />
    <rect x="14" y="4" width="4" height="16" />
    """
  end

  defp paths(:chevron) do
    assigns = %{}

    ~H"""
    <path d="M6 9l6 6 6-6" />
    """
  end

  defp paths(:sun) do
    assigns = %{}

    ~H"""
    <circle cx="12" cy="12" r="4" />
    <path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M4.93 19.07l1.41-1.41M17.66 6.34l1.41-1.41" />
    """
  end

  defp paths(:moon) do
    assigns = %{}

    ~H"""
    <path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z" />
    """
  end

  defp paths(:auto_theme) do
    assigns = %{}

    ~H"""
    <circle cx="12" cy="12" r="9" />
    <path d="M12 3a9 9 0 0 1 0 18z" fill="currentColor" stroke="none" />
    """
  end

  defp paths(:pencil) do
    assigns = %{}

    ~H"""
    <path d="M12 20h9" />
    <path d="M16.5 3.5a2.12 2.12 0 0 1 3 3L7 19l-4 1 1-4 12.5-12.5z" />
    """
  end

  defp paths(:more) do
    assigns = %{}

    ~H"""
    <circle cx="5" cy="12" r="1" fill="currentColor" />
    <circle cx="12" cy="12" r="1" fill="currentColor" />
    <circle cx="19" cy="12" r="1" fill="currentColor" />
    """
  end

  defp paths(:copy) do
    assigns = %{}

    ~H"""
    <rect x="9" y="9" width="13" height="13" rx="2" />
    <path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1" />
    """
  end

  defp paths(:bluetooth) do
    assigns = %{}

    ~H"""
    <path d="M7 7l10 10-5 5V2l5 5L7 17" />
    """
  end

  defp paths(:headphones) do
    assigns = %{}

    ~H"""
    <path d="M4 14v-2a8 8 0 0 1 16 0v2" />
    <rect x="2" y="14" width="5" height="7" rx="1.5" />
    <rect x="17" y="14" width="5" height="7" rx="1.5" />
    """
  end

  defp paths(:plus) do
    assigns = %{}

    ~H"""
    <path d="M12 5v14M5 12h14" />
    """
  end

  defp paths(:search) do
    assigns = %{}

    ~H"""
    <circle cx="11" cy="11" r="7" />
    <path d="M21 21l-4.3-4.3" />
    """
  end

  defp paths(:battery) do
    assigns = %{}

    ~H"""
    <rect x="2" y="8" width="16" height="9" rx="2" />
    <path d="M21 11v3" />
    """
  end

  defp paths(:chip) do
    assigns = %{}

    ~H"""
    <rect x="6" y="6" width="12" height="12" rx="2" />
    <path d="M9 2v4M15 2v4M9 18v4M15 18v4M2 9h4M2 15h4M18 9h4M18 15h4" />
    """
  end

  defp paths(:mic) do
    assigns = %{}

    ~H"""
    <path d="M12 2a3 3 0 0 0-3 3v6a3 3 0 0 0 6 0V5a3 3 0 0 0-3-3z" />
    <path d="M19 10v1a7 7 0 0 1-14 0v-1M12 18v4M8 22h8" />
    """
  end

  defp paths(:usb) do
    assigns = %{}

    ~H"""
    <rect x="7" y="3" width="10" height="8" rx="1" />
    <path d="M10 3v-1M14 3v-1" />
    <path d="M9 11v4a3 3 0 0 0 3 3 3 3 0 0 0 3-3v-4" />
    <path d="M12 18v4" />
    """
  end

  # USB storage drive: a drive face — rounded body, activity LED, label line.
  defp paths(:drive) do
    assigns = %{}

    ~H"""
    <rect x="4" y="7" width="16" height="10" rx="2" />
    <circle cx="16.5" cy="12" r="1.2" fill="currentColor" stroke="none" />
    <path d="M7 12h5" />
    """
  end

  defp paths(:folder) do
    assigns = %{}

    ~H"""
    <path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7z" />
    """
  end

  defp paths(:folder_plus) do
    assigns = %{}

    ~H"""
    <path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7z" />
    <path d="M12 11v4M10 13h4" />
    """
  end

  defp paths(:star) do
    assigns = %{}

    ~H"""
    <path d="M12 3l2.8 5.7 6.2.9-4.5 4.4 1.1 6.2L12 17.3 6.4 20.2l1.1-6.2L3 9.6l6.2-.9z" />
    """
  end

  defp paths(:eye_off) do
    assigns = %{}

    ~H"""
    <path d="M10.6 5.1A10 10 0 0 1 12 5c6 0 10 7 10 7a17 17 0 0 1-2.7 3.4M6.6 6.6C3.9 8.4 2 12 2 12s4 7 10 7a9.7 9.7 0 0 0 5.4-1.6" />
    <path d="M9.9 9.9a3 3 0 0 0 4.2 4.2M3 3l18 18" />
    """
  end

  defp paths(:trash) do
    assigns = %{}

    ~H"""
    <path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3" />
    """
  end

  defp paths(:list) do
    assigns = %{}

    ~H"""
    <path d="M4 6h12M4 12h12M4 18h8M18 15v6M15 18h6" />
    """
  end

  defp paths(:unlock) do
    assigns = %{}

    ~H"""
    <rect x="4" y="11" width="16" height="10" rx="2" />
    <path d="M8 11V7a4 4 0 0 1 7.5-2" />
    """
  end

  defp paths(:zap) do
    assigns = %{}

    ~H"""
    <path d="M13 2L4 14h7l-1 8 9-12h-7z" />
    """
  end

  # Speaker glyph with mute slash + wave-count variants. Drawn here
  # rather than as a `paths/1` clause because the wave count depends
  # on volume level (0 → no waves, 1+ → one wave, 60+ → two waves),
  # which is a per-call decision the caller makes.
  attr(:size, :integer, default: 22)
  attr(:muted, :boolean, default: false)
  attr(:level, :integer, default: 1)
  attr(:stroke, :float, default: 1.7)
  attr(:class, :string, default: nil)

  def speaker_glyph(assigns) do
    ~H"""
    <svg
      width={@size}
      height={@size}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width={@stroke}
      stroke-linecap="round"
      stroke-linejoin="round"
      class={@class}
    >
      <path d="M3 9v6h3l5 4V5L6 9H3z" />
      <path :if={not @muted and @level >= 1} d="M15 9a4 4 0 0 1 0 6" />
      <path :if={not @muted and @level >= 2} d="M18 6a8 8 0 0 1 0 12" />
      <path :if={@muted} d="M16 9l5 6M21 9l-5 6" />
    </svg>
    """
  end

  # Small Bluetooth "corner" badge overlaid on an audio-output tile to
  # mark it as a Bluetooth (A2DP) output. Positioned by the caller
  # (absolute, bottom-right); this renders just the accent disc + rune.
  attr(:class, :string, default: nil)

  def bt_corner_glyph(assigns) do
    ~H"""
    <span class={[
      "w-4 h-4 rounded-full bg-accent text-white border-2 border-surface",
      "flex items-center justify-center",
      @class
    ]}>
      <svg width="8" height="8" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round">
        <path d="M7 7l10 10-5 5V2l5 5L7 17" />
      </svg>
    </span>
    """
  end

  # Port-kind glyphs (drawn separately from outline icons since they have
  # mixed fills/strokes and meaningful color tints).
  attr(:kind, :atom, required: true)
  attr(:size, :integer, default: 20)

  def port_glyph(assigns) do
    ~H"""
    <svg width={@size} height={@size} viewBox="0 0 24 24">
      {kind_glyph(@kind)}
    </svg>
    """
  end

  defp kind_glyph(:zwave) do
    assigns = %{}

    ~H"""
    <path
      d="M3 15a9 9 0 0 1 18 0M6.5 15a5.5 5.5 0 0 1 11 0M10 15a2 2 0 0 1 4 0"
      stroke="currentColor"
      stroke-width="1.6"
      fill="none"
      stroke-linecap="round"
    />
    """
  end

  defp kind_glyph(:zigbee) do
    assigns = %{}

    ~H"""
    <path
      d="M5 6h14L5 18h14"
      stroke="currentColor"
      stroke-width="1.6"
      fill="none"
      stroke-linecap="round"
      stroke-linejoin="round"
    />
    """
  end

  defp kind_glyph(:ir) do
    assigns = %{}

    ~H"""
    <circle cx="12" cy="12" r="2" fill="currentColor" />
    <path
      d="M7 12a5 5 0 0 1 10 0M4 12a8 8 0 0 1 16 0"
      stroke="currentColor"
      stroke-width="1.6"
      fill="none"
      stroke-linecap="round"
    />
    """
  end

  defp kind_glyph(:rs232) do
    assigns = %{}

    ~H"""
    <rect x="3" y="8" width="18" height="8" rx="2" stroke="currentColor" stroke-width="1.6" fill="none" />
    <path
      d="M7 12h.01M10 12h.01M13 12h.01M16 12h.01"
      stroke="currentColor"
      stroke-width="2"
      stroke-linecap="round"
    />
    """
  end

  defp kind_glyph(:rs485) do
    assigns = %{}

    ~H"""
    <rect x="3" y="9" width="18" height="6" rx="1.5" stroke="currentColor" stroke-width="1.6" fill="none" />
    <path
      d="M8 6v3M16 6v3M8 15v3M16 15v3"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
    />
    """
  end

  defp kind_glyph(:ttl) do
    assigns = %{}

    ~H"""
    <path
      d="M4 8v8M8 8v8M12 8v8M16 8v8M20 8v8"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
    />
    """
  end

  defp kind_glyph(:bluetooth) do
    assigns = %{}

    ~H"""
    <path
      d="M7 7l10 10-5 5V2l5 5L7 17"
      stroke="currentColor"
      stroke-width="1.6"
      fill="none"
      stroke-linecap="round"
      stroke-linejoin="round"
    />
    """
  end

  defp kind_glyph(:audio) do
    assigns = %{}

    ~H"""
    <path
      d="M3 9v6h3l5 4V5L6 9H3z"
      stroke="currentColor"
      stroke-width="1.6"
      fill="none"
      stroke-linecap="round"
      stroke-linejoin="round"
    />
    <path d="M15 9a4 4 0 0 1 0 6M18 6a8 8 0 0 1 0 12" stroke="currentColor" stroke-width="1.6" fill="none" stroke-linecap="round" />
    """
  end

  defp kind_glyph(:drive) do
    assigns = %{}

    ~H"""
    <rect x="4" y="7" width="16" height="10" rx="2" stroke="currentColor" stroke-width="1.6" fill="none" />
    <circle cx="16.5" cy="12" r="1.2" fill="currentColor" />
    <path d="M7 12h5" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" />
    """
  end

  defp kind_glyph(:halow) do
    assigns = %{}

    ~H"""
    <path
      d="M3 10a13 13 0 0 1 18 0M6.5 13.5a8 8 0 0 1 11 0M10 17a3 3 0 0 1 4 0"
      stroke="currentColor"
      stroke-width="1.6"
      fill="none"
      stroke-linecap="round"
    />
    <circle cx="12" cy="20" r="1.2" fill="currentColor" />
    """
  end

  defp kind_glyph(_) do
    assigns = %{}

    ~H"""
    <circle cx="12" cy="12" r="3" stroke="currentColor" stroke-width="1.6" fill="none" />
    """
  end
end
