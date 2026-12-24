defmodule SetlistifyWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  The default components use Tailwind CSS, a utility-first CSS framework.
  See the [Tailwind CSS documentation](https://tailwindcss.com) to learn
  how to customize them or feel free to swap in another framework altogether.

  Icons are provided by [heroicons](https://heroicons.com). See `icon/1` for usage.
  """
  use Phoenix.Component
  use Gettext, backend: SetlistifyWeb.Gettext

  alias Phoenix.LiveView.JS

  @doc """
  Renders flash notices.

  ## Examples

      <.flash kind={:info} flash={@flash} />
      <.flash kind={:info} phx-mounted={show("#flash")}>Welcome Back!</.flash>
  """
  attr :id, :string, doc: "the optional id of flash container"
  attr :flash, :map, default: %{}, doc: "the map of flash messages to display"
  attr :title, :string, default: nil
  attr :kind, :atom, values: [:info, :error], doc: "used for styling and flash lookup"
  attr :rest, :global, doc: "the arbitrary HTML attributes to add to the flash container"

  slot :inner_block, doc: "the optional inner block that renders the flash message"

  def flash(assigns) do
    assigns = assign_new(assigns, :id, fn -> "flash-#{assigns.kind}" end)

    ~H"""
    <div
      :if={msg = render_slot(@inner_block) || Phoenix.Flash.get(@flash, @kind)}
      id={@id}
      phx-click={JS.push("lv:clear-flash", value: %{key: @kind}) |> hide("##{@id}")}
      role="alert"
      class={[
        "fixed top-2 right-2 mr-2 w-80 sm:w-96 z-50 rounded-lg p-3 ring-1",
        @kind == :info && "bg-emerald-900 text-emerald-100 ring-emerald-500",
        @kind == :error && "bg-rose-900 text-rose-100 shadow-md ring-rose-500"
      ]}
      {@rest}
    >
      <p :if={@title} class="flex items-center gap-1.5 text-sm font-semibold leading-6">
        <.icon :if={@kind == :info} name="hero-information-circle-mini" class="h-4 w-4" />
        <.icon :if={@kind == :error} name="hero-exclamation-circle-mini" class="h-4 w-4" /> {@title}
      </p>
      <p class="mt-2 text-sm leading-5">{msg}</p>
      <button
        type="button"
        class="group absolute top-1 right-1 p-2 cursor-pointer"
        aria-label={gettext("close")}
      >
        <.icon name="hero-x-mark-solid" class="h-5 w-5 opacity-40 group-hover:opacity-70" />
      </button>
    </div>
    """
  end

  @doc """
  Renders a button.

  ## Examples

      <.button>Send!</.button>
      <.button phx-click="go" class="ml-2">Send!</.button>
  """
  attr :type, :string, default: nil
  attr :class, :string, default: nil
  attr :rest, :global, include: ~w(disabled form name value)

  slot :inner_block, required: true

  def button(assigns) do
    ~H"""
    <button
      type={@type}
      class={[
        "phx-submit-loading:opacity-75 rounded-full bg-emerald-500 hover:bg-emerald-400 px-8 py-3",
        "text-base font-semibold text-black transition-colors",
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  @doc """
  Generates a generic error message.
  """
  slot :inner_block, required: true

  def error(assigns) do
    ~H"""
    <p class="mt-3 flex gap-3 text-sm leading-6 text-rose-600">
      <.icon name="hero-exclamation-circle-mini" class="mt-0.5 h-5 w-5 flex-none" />
      {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are extracted from the `deps/heroicons` directory and bundled within
  your compiled app.css by the plugin in `assets/vendor/heroicons.js`.

  ## Examples

      <.icon name="hero-x-mark-solid" />
      <.icon name="hero-arrow-path" class="ml-1 w-3 h-3 animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :any, default: nil
  attr :rest, :global

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} {@rest} />
    """
  end

  ## JS Commands

  def show(js \\ %JS{}, selector) do
    JS.show(js,
      to: selector,
      time: 300,
      transition:
        {"transition-all ease-out duration-300", "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
         "opacity-100 translate-y-0 sm:scale-100"}
    )
  end

  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 200,
      transition:
        {"transition-all ease-in duration-200", "opacity-100 translate-y-0 sm:scale-100",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"}
    )
  end

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(SetlistifyWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(SetlistifyWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc """
  Renders the Setlistify logo (a vinyl record with grooves).
  """
  def logo(assigns) do
    ~H"""
    <div class="w-8 h-8 bg-emerald-500 rounded-full flex items-center justify-center relative">
      <%!-- Record grooves with better spacing and contrast --%>
      <div class="absolute w-7 h-7 border-[1.5px] border-black/20 rounded-full"></div>
      <div class="absolute w-5 h-5 border-[1.5px] border-black/20 rounded-full"></div>
      <div class="absolute w-3 h-3 border border-black/20 rounded-full"></div>

      <%!-- Center hole --%>
      <div class="w-2 h-2 bg-black rounded-full"></div>
    </div>
    """
  end

  @doc """
  Renders a hero section with centered content.
  """
  attr :class, :string, default: nil
  slot :inner_block, required: true

  def hero_section(assigns) do
    ~H"""
    <section class={["h-[calc(100vh-6rem)] flex flex-col", @class]}>
      {render_slot(@inner_block)}
    </section>
    """
  end

  @doc """
  Renders rotating text with animation.
  """
  attr :texts, :list, required: true
  attr :class, :string, default: nil
  attr :text_class, :string, default: nil

  def rotating_text(assigns) do
    # When @text_class is provided, it completely replaces the default text styles
    assigns =
      assign(
        assigns,
        :computed_text_classes,
        if assigns[:text_class] do
          assigns.text_class
        else
          "text-emerald-300 text-lg sm:text-xl md:text-2xl font-medium text-center px-4"
        end
      )

    ~H"""
    <div class={["w-full h-12 flex justify-center items-center", @class]}>
      <div
        id="rotating-text"
        class={[@computed_text_classes]}
        phx-hook="RotatingText"
        phx-update="ignore"
        data-texts={JSON.encode!(@texts)}
      >
        <span>{List.first(@texts)}</span>
      </div>
    </div>
    """
  end

  @doc """
  Renders a step card for the "How it Works" section.
  """
  attr :number, :integer, required: true
  attr :title, :string, required: true
  attr :class, :string, default: nil
  slot :inner_block, required: true

  def step_card(assigns) do
    ~H"""
    <div class={[
      "bg-black/30 backdrop-blur-sm border border-gray-800 rounded-xl p-6 flex flex-col items-center text-center",
      @class
    ]}>
      <div class="w-16 h-16 bg-emerald-500 rounded-full flex items-center justify-center text-black font-bold text-2xl mb-4">
        {@number}
      </div>
      <h3 class="text-xl font-semibold mb-3">{@title}</h3>
      <p class="text-gray-400 leading-relaxed">
        {render_slot(@inner_block)}
      </p>
    </div>
    """
  end

  @doc """
  Renders a section container with consistent padding.
  """
  attr :id, :string, default: nil
  attr :class, :string, default: nil
  slot :inner_block, required: true

  def section_container(assigns) do
    ~H"""
    <section id={@id} class={["py-8 sm:py-20 px-4", @class]}>
      <div class="max-w-6xl mx-auto">
        {render_slot(@inner_block)}
      </div>
    </section>
    """
  end
end
