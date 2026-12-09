/** Tailwind is used ONLY by the ported store pages in src/clone. The landing page and the 3D explorer
 *  keep their own hand-written CSS. The theme below re-maps the ported app's colour / font / radius / shadow
 *  tokens onto the Delite design system (src/styles.css): flat surfaces, near-black + warm off-white,
 *  ONE accent, Syne for headings and Inter for everything else. Changing a token here re-skins every page. */
export default {
  content: ['./src/clone/**/*.{js,ts,jsx,tsx}'],
  corePlugins: { container: false }, // our own .container lives in styles.css
  theme: {
    extend: {
      colors: {
        ink: '#0b0b0c',
        paper: '#f4f4f2',
        line: '#dcdcd8',
        charcoal: { DEFAULT: '#141416', soft: '#1c1c1f', deep: '#0b0b0c' },
        steel: { 50: '#ecece9', 100: '#e2e2de', 200: '#cfcfca', 300: '#a9a9a4', 400: '#8a8a85', 500: '#6c6c68', 600: '#505053', 700: '#3a3a3c', 900: '#1c1c1f' },
        accent: { DEFAULT: '#e5401c', 600: '#cf3715', 700: '#b32f12', 100: '#fbdcd3', 50: '#fdeee9' },
        badge: { new: '#1f8f6b', sale: '#cf3715' },
        // the original navy "brand" ramp becomes the Delite ink ramp, with the single accent for emphasis
        brand: { DEFAULT: '#0b0b0c', 50: '#f1f1ee', 100: '#e2e2de', 300: '#a9a9a4', 400: '#3a3a3c', 500: '#e5401c', 600: '#1c1c1f', 700: '#0b0b0c', 900: '#0b0b0c' },
        gold: { DEFAULT: '#e5401c', 600: '#cf3715' },
        sale: { DEFAULT: '#e5401c' },
        lavender: { 50: '#f1f1ee', 100: '#e2e2de' },
      },
      borderColor: { DEFAULT: '#dcdcd8' },
      fontFamily: {
        display: ['Syne', 'Hind', 'Hind Vadodara', 'Helvetica Neue', 'Arial', 'sans-serif'],
        sans: ['Inter', 'Hind', 'Hind Vadodara', 'ui-sans-serif', 'system-ui', 'sans-serif'],
        mono: ['Inter', 'Hind', 'Hind Vadodara', 'ui-sans-serif', 'system-ui', 'sans-serif'],
      },
      borderRadius: {
        sm: '6px',
        DEFAULT: '8px',
        md: '10px',
        lg: '12px',
        xl: '16px',
        '2xl': '20px',
        '3xl': '24px',
      },
      boxShadow: {
        card: '0 0 0 1px rgba(11,11,12,0.06)',
        lift: '0 14px 34px -18px rgba(11,11,12,0.28)',
      },
      // flat design: the decorative gradients / grids of the original become plain surfaces
      backgroundImage: {
        'diagonal-lines': 'none',
        'grain-dark': 'none',
        'grain-navy': 'none',
        'grid-navy': 'none',
      },
      letterSpacing: { tightish: '-0.01em', widish: '0.06em' },
      keyframes: {
        marquee: { '0%': { transform: 'translateX(0)' }, '100%': { transform: 'translateX(-50%)' } },
        fadeUp: { '0%': { opacity: '0', transform: 'translateY(14px)' }, '100%': { opacity: '1', transform: 'translateY(0)' } },
        cartBounce: {
          '0%': { transform: 'scale(1)' },
          '35%': { transform: 'scale(1.15)' },
          '65%': { transform: 'scale(0.96)' },
          '100%': { transform: 'scale(1)' },
        },
        cartHighlight: { '0%': { backgroundColor: 'rgba(229,64,28,0.10)' }, '100%': { backgroundColor: 'transparent' } },
      },
      animation: {
        marquee: 'marquee 32s linear infinite',
        fadeUp: 'fadeUp 0.6s ease both',
        cartBounce: 'cartBounce 320ms ease-out',
        cartHighlight: 'cartHighlight 800ms ease-out',
      },
    },
  },
  plugins: [],
};
