defmodule HandbeanProbe.IosMarkdownHostTest do
  use ExUnit.Case, async: true

  @mob_ios Path.expand("deps/mob/ios")
  @script Path.expand("ios/patch_markdown_host.sh")

  test "forwards markdown props and routes assistant text to the native renderer" do
    if not (File.dir?(@mob_ios) and File.exists?(@script)) do
      flunk("iOS markdown patch needs deps/mob/ios and ios/patch_markdown_host.sh")
    end

    out = Path.join(System.tmp_dir!(), "handbean-md-#{System.unique_integer([:positive])}")
    File.mkdir_p!(out)

    {_, 0} =
      System.cmd("bash", [
        @script,
        @mob_ios,
        Path.join(out, "MobNode.h"),
        Path.join(out, "MobNode.m"),
        Path.join(out, "mob_nif.m"),
        Path.join(out, "MobRootView.swift"),
        Path.join(out, "MobBoxDecoration.swift")
      ])

    header = File.read!(Path.join(out, "MobNode.h"))
    assert header =~ "@property(nonatomic) BOOL markdown;"
    assert header =~ "@property(nonatomic) BOOL markdownStreaming;"

    nif = File.read!(Path.join(out, "mob_nif.m"))
    assert nif =~ ~s([MOB_PROP_markdown] = @"markdown")
    assert nif =~ ~s([MOB_PROP_markdown_streaming] = @"markdown_streaming")
    assert nif =~ "node.markdown = [markdown boolValue];"
    assert nif =~ "node.markdownStreaming = [markdownStreaming boolValue];"

    root = File.read!(Path.join(out, "MobRootView.swift"))
    assert root =~ "HandbeanMarkdownText("
    assert root =~ "streaming: node.markdownStreaming"
    assert root =~ "Text(node.text ?? \"\")"

    File.rm_rf!(out)
  end

  if :os.type() == {:unix, :darwin} do
    test "native markdown preserves block boundaries, list numbering, code and links" do
      out = Path.join(System.tmp_dir!(), "handbean-md-text-#{System.unique_integer([:positive])}")
      File.mkdir_p!(out)
      on_exit(fn -> File.rm_rf(out) end)
      main = Path.join(out, "main.swift")
      binary = Path.join(out, "markdown-test")

      File.write!(main, ~S'''
      import Foundation

      let source = """
      ## 标题 🫘

      Hello **bold** and [link](https://example.org).

      - First
      - Second
        - Nested

      3. Three
      4. Four

      > Quote

      ```swift
      let x = 1
      - literal
      ```

      Done
      """
      let parsed = HandbeanMarkdown.parse(source)
      let text = String(parsed.characters)
      let lines = text.components(separatedBy: .newlines)
      precondition(text.contains("标题 🫘\n\nHello bold and link."))
      for item in ["First", "Second", "Nested"] {
          precondition(lines.contains { $0.hasSuffix(item) && $0 != item })
      }
      precondition(lines.contains("3. Three") && lines.contains("4. Four"))
      precondition(text.contains("let x = 1\n- literal\n"))
      precondition(text.hasSuffix("\n\nDone"))
      precondition(parsed.runs.contains { $0.link == URL(string: "https://example.org") })
      precondition(parsed.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })

      let partial = HandbeanMarkdown.parse("Before\n\n```swift\nlet x = 1")
      precondition(String(partial.characters).contains("Before\n\nlet x = 1"))
      print("markdown semantics passed")
      ''')

      assert {_, 0} =
               System.cmd("xcrun", ["swiftc", "ios/HandbeanMarkdown.swift", main, "-o", binary],
                 stderr_to_stdout: true
               )

      assert {"markdown semantics passed\n", 0} = System.cmd(binary, [], stderr_to_stdout: true)
    end
  end
end
