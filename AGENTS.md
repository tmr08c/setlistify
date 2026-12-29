This is a Phoenix 1.8 / LiveView 1.2 web application. It has no database (no Ecto).

## Project guidelines

- Run `mix precommit` when you are done with all changes, and fix any issues it reports
- Use `Req` for HTTP requests. **Avoid** `:httpoison`, `:tesla`, and `:httpc`
- For exact docs of a locked dependency, use `mix usage_rules.search_docs` instead of relying on memory

### Phoenix 1.8 conventions

- **Always** begin LiveView templates with `<Layouts.app flash={@flash} ...>` wrapping all inner content. `Layouts` is already aliased in `setlistify_web.ex`
- If you hit errors about a missing `current_scope` assign, move the route into the proper `live_session` and pass `current_scope` to `<Layouts.app>`
- `<.flash_group>` lives in the `Layouts` module. Only call it from `layouts.ex`
- Use the `<.icon name="hero-x-mark" class="w-5 h-5"/>` component for icons, never `Heroicons` modules
- Use the `<.input>` component from `core_components.ex` for form inputs. Overriding its `class` drops the default classes, so your classes must fully style the input
- Use LiveView streams for collections (see the linked LiveView rules below)

### JS and CSS

- Tailwind CSS v4 needs no `tailwind.config.js`. Keep this import syntax in `app.css`:

      @import "tailwindcss" source(none);
      @source "../css";
      @source "../js";
      @source "../../lib/setlistify_web";

- **Never** use `@apply` when writing raw CSS
- Write your own Tailwind components. Do not use daisyUI
- Only the `app.js` and `app.css` bundles are supported. Import vendor deps into them instead of referencing external `src`/`href` in layouts, and never write inline `<script>` tags in templates
- **Known exception — Apple MusicKit v3**: Apple does not publish MusicKit as an npm
  package, and its license header prohibits copying, modifying, or re-hosting the file.
  The CDN `<script src="https://js-cdn.music.apple.com/musickit/v3/musickit.js">` tag in
  `app.html.heex` is the only supported delivery mechanism. It is conditionally injected
  (see the private `needs_music_kit?/1` helper in `SetlistifyWeb.Layouts`). See issue #151.

### UI/UX

- Aim for polished, modern UI: clean typography, spacing, and layout balance
- Add subtle micro-interactions (hover effects, smooth transitions) and loading states


<!-- usage-rules-start -->
<!-- usage_rules-start -->
## usage_rules usage
_A config-driven dev tool for Elixir projects to manage AGENTS.md files and agent skills from dependencies_

[usage_rules usage rules](deps/usage_rules/usage-rules.md)
<!-- usage_rules-end -->
<!-- phoenix:phoenix-start -->
## phoenix:phoenix usage
[phoenix:phoenix usage rules](deps/phoenix/usage-rules/phoenix.md)
<!-- phoenix:phoenix-end -->
<!-- phoenix:html-start -->
## phoenix:html usage
[phoenix:html usage rules](deps/phoenix/usage-rules/html.md)
<!-- phoenix:html-end -->
<!-- phoenix:liveview-start -->
## phoenix:liveview usage
[phoenix:liveview usage rules](deps/phoenix/usage-rules/liveview.md)
<!-- phoenix:liveview-end -->
<!-- usage-rules-end -->
