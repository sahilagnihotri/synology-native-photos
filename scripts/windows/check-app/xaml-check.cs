// Checks the XAML of a WinUI app against the real WinUI metadata, and writes the C# that stands in for
// the output of the XAML compiler: InitializeComponent, a field per x:Name, and "event += handler" lines
// (with #line), so that the C# compiler checks names and signatures of handlers.
// Usage: xaml-check <app folder> <file with reference paths> <output folder>
#:package System.Reflection.MetadataLoadContext@10.0.0
#:property PublishAot=false
#nullable disable
using System.Globalization; using System.Reflection; using System.Text; using System.Text.RegularExpressions; using System.Xml; using System.Xml.Linq;
var (app, refs, outDir) = (Path.GetFullPath(args[0]), File.ReadAllLines(args[1]).Where(File.Exists).ToArray(), args[2]);
const string P = "http://schemas.microsoft.com/winfx/2006/xaml/presentation", XX = "http://schemas.microsoft.com/winfx/2006/xaml";
XNamespace x = XX;
string[] spaces = ["Microsoft.UI.Xaml", "Microsoft.UI.Xaml.Controls", "Microsoft.UI.Xaml.Controls.Primitives", "Microsoft.UI.Xaml.Media", "Microsoft.UI.Xaml.Media.Animation", "Microsoft.UI.Xaml.Media.Imaging", "Microsoft.UI.Xaml.Automation", "Microsoft.UI.Xaml.Shapes", "Microsoft.UI.Xaml.Documents", "Microsoft.UI.Xaml.Data", "Microsoft.UI.Xaml.Input", "Microsoft.UI.Xaml.Navigation"];
using var ctx = new MetadataLoadContext(new PathAssemblyResolver(refs.GroupBy(Path.GetFileName).Select(g => g.First())), "System.Runtime");
var asms = refs.Select(r => { try { return ctx.LoadFromAssemblyPath(r); } catch (Exception) { return null; } }).Where(a => a != null).ToArray();
Type Find(string full) => asms.Select(a => a.GetType(full)).FirstOrDefault(t => t != null);
int errors = 0, elements = 0, attributes = 0, events = 0, keysUsed = 0; var unchecked_ = new SortedSet<string>();
var cur = "";
void Err(IXmlLineInfo at, string m) { errors++; Console.WriteLine($"{cur}({at?.LineNumber ?? 1},{at?.LinePosition ?? 1}): error XAMLCHK: {m}"); }

// Keys: the WinUI theme file, and the app's App.xaml.
var generic = refs.Where(r => r.EndsWith("Microsoft.WinUI.dll")).Select(r => Path.Combine(Path.GetDirectoryName(r), "Microsoft.WinUI/Themes/generic.xaml")).First(File.Exists);
var keys = new Dictionary<string, string>(); // key to the TargetType of a style, or ""
void Keys(XDocument d) { foreach (var e in d.Descendants()) if ((string)e.Attribute(x + "Key") is { } k) keys[k] = e.Name.LocalName == "Style" ? (string)e.Attribute("TargetType") ?? "" : ""; }
Keys(XDocument.Load(generic));
var fromWinUI = keys.Count;
var files = Directory.GetFiles(app, "*.xaml", SearchOption.AllDirectories).Where(f => !f.Contains("/obj/") && !f.Contains("/bin/")).Order().ToArray();
var docs = files.ToDictionary(f => f, f => XDocument.Load(f, LoadOptions.SetLineInfo));
foreach (var (f, d) in docs) if (d.Root.Name.LocalName == "Application") Keys(d);
// The system provides these, no XAML file defines them.
foreach (var k in new[] { "SystemAccentColor" }) keys.TryAdd(k, "");

PropertyInfo Prop(Type t, string n) { for (; t != null; t = t.BaseType) if (t.GetProperty(n, BindingFlags.Public | BindingFlags.Instance | BindingFlags.DeclaredOnly) is { } p) return p; return null; }
EventInfo Event(Type t, string n) { for (; t != null; t = t.BaseType) if (t.GetEvent(n, BindingFlags.Public | BindingFlags.Instance | BindingFlags.DeclaredOnly) is { } p) return p; return null; }
MethodInfo Attached(Type t, string n) { for (; t != null; t = t.BaseType) if (t.GetMethods(BindingFlags.Public | BindingFlags.Static | BindingFlags.DeclaredOnly).FirstOrDefault(m => m.Name == "Set" + n) is { } p) return p; return null; }
bool Is(Type t, string full) { for (var b = t; b != null; b = b.BaseType) if (b.FullName == full) return true; return t != null && t.GetInterfaces().Any(i => i.FullName == full); }
bool Fits(Type to, Type from) => to.FullName == "System.Object" || Is(from, to.FullName);
bool Collection(Type t) => t.GetInterfaces().Append(t).Any(i => i.IsGenericType && i.GetGenericTypeDefinition().FullName is "System.Collections.Generic.ICollection`1" or "System.Collections.Generic.IList`1");
// Null for a type of this app: the C# compiler checks that one.
(Type Type, string Name) Resolve(string ns, string name, IXmlLineInfo at)
{
    if (ns == XX) return (Find("System." + name), "global::System." + name);
    if (ns == P) { foreach (var s in spaces) if (Find(s + "." + name) is { } t) return (t, "global::" + t.FullName); Err(at, $"unknown type {name}"); return default; }
    if (ns.StartsWith("using:")) { var full = ns[6..] + "." + name; return (Find(full), "global::" + full); }
    Err(at, $"unknown namespace {ns}"); return default;
}
void Key(string key, Type want, IXmlLineInfo at)
{
    keysUsed++;
    if (!keys.TryGetValue(key, out var target)) { Err(at, $"no resource with the key {key}"); return; }
    if (want != null && target != "" && Resolve(P, target[(target.IndexOf(':') + 1)..], at).Type is { } t && !Is(want, t.FullName)) Err(at, $"style {key} is for {target}, not for {want.Name}");
}
void Value(Type type, string v, Type owner, IXmlLineInfo at, string what)
{
    if (v.StartsWith('{') && !v.StartsWith("{}"))
    {
        var m = Regex.Match(v, @"^\{(StaticResource|ThemeResource)\s+([\w.]+)\}$");
        if (m.Success) Key(m.Groups[2].Value, type.Name == "Style" ? owner : null, at); else unchecked_.Add($"{what} = {v}");
        return;
    }
    if (type.IsGenericType && type.Name.StartsWith("Nullable")) type = type.GetGenericArguments()[0];
    bool Num(string s) => double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out _);
    bool Nums(params int[] counts) { var p = v.Split([',', ' '], StringSplitOptions.RemoveEmptyEntries); return counts.Contains(p.Length) && p.All(Num); }
    bool OneOf(Type e) => v.Split(',').All(s => e.GetFields(BindingFlags.Public | BindingFlags.Static).Any(f => f.Name == s.Trim()));
    bool Color(string s) => Regex.IsMatch(s, "^#([0-9A-Fa-f]{3,4}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$") || Find("Microsoft.UI.Colors").GetProperty(s) != null;
    bool? ok = type.IsEnum ? OneOf(type) : type.FullName switch
    {
        "System.String" or "System.Object" or "System.Uri" or "Microsoft.UI.Xaml.Media.FontFamily" or "Microsoft.UI.Xaml.Media.ImageSource" => true,
        "System.Boolean" => bool.TryParse(v, out _),
        "System.Double" or "System.Single" => v == "Auto" || Num(v),
        "System.Int32" => int.TryParse(v, out _),
        "Microsoft.UI.Xaml.Thickness" => Nums(1, 2, 4), "Microsoft.UI.Xaml.CornerRadius" => Nums(1, 4),
        "Microsoft.UI.Xaml.GridLength" => v == "Auto" || v == "*" || Num(v) || v.EndsWith('*') && Num(v[..^1]),
        "Microsoft.UI.Xaml.Media.Brush" or "Windows.UI.Color" => Color(v),
        "Microsoft.UI.Xaml.Controls.IconElement" => OneOf(Find("Microsoft.UI.Xaml.Controls.Symbol")),
        "Microsoft.UI.Xaml.Input.InputScope" => OneOf(Find("Microsoft.UI.Xaml.Input.InputScopeNameValue")),
        _ => null
    };
    if (ok == false) Err(at, $"{what}: '{v}' is not a {type.Name}");
    if (ok == null) unchecked_.Add($"{what} ({type.FullName}) = {v}");
    if ((v.StartsWith("ms-appx:///")) && !File.Exists(Path.Combine(app, v[11..]))) Err(at, $"no file {v}");
}

Directory.CreateDirectory(outDir);
foreach (var old in Directory.GetFiles(outDir, "*.g.cs")) File.Delete(old);
foreach (var (file, doc) in docs)
{
    cur = file; int n = 0; var fields = new StringBuilder(); var body = new StringBuilder(); var names = new List<string>();
    var cls = (string)doc.Root.Attribute(x + "Class");
    void Walk(XElement e)
    {
        elements++;
        var (type, name) = Resolve(e.Name.NamespaceName, e.Name.LocalName, e);
        if (name == null) return;
        if (e.Name.NamespaceName == XX) return; // x:String and the like
        var v = $"e{++n}"; var root = e == doc.Root;
        int Line(IXmlLineInfo i) => i.LineNumber;
        void Emit(IXmlLineInfo at, string code) => body.Append($"#line {Line(at)} \"{file}\"\n            {code}\n#line hidden\n");
        if (root) body.Append($"            var {v} = this;\n"); else if (type is { IsAbstract: true } || type != null && !type.GetConstructors().Any(c => c.GetParameters().Length == 0)) Err(e, $"{e.Name.LocalName} cannot be made in XAML"); else Emit(e, $"var {v} = new {name}();");
        foreach (var a in e.Attributes())
        {
            attributes++;
            if (a.IsNamespaceDeclaration) continue;
            if (a.Name.NamespaceName == XX)
            {
                if (a.Name.LocalName == "Name") { names.Add(a.Value); fields.Append($"#line {Line(a)} \"{file}\"\n        {(string)e.Attribute(x + "FieldModifier") ?? "private"} {name} {a.Value};\n#line hidden\n"); }
                else if (a.Name.LocalName is not ("Class" or "Key" or "FieldModifier")) unchecked_.Add("x:" + a.Name.LocalName);
                continue;
            }
            var an = a.Name.LocalName;
            if (an.Contains('.'))
            {
                var (o, _) = Resolve(a.Name.NamespaceName == "" ? P : a.Name.NamespaceName, an.Split('.')[0], a);
                if (o == null) continue;
                if (Attached(o, an.Split('.')[1]) is { } s) Value(s.GetParameters()[1].ParameterType, a.Value, null, a, an); else Err(a, $"no attached property {an}");
            }
            else if (e.Name.LocalName == "Setter" && an is "Property" or "Value")
            {
                if (an != "Property") continue;
                var target = Resolve(P, (string)e.Parent.Attribute("TargetType"), e).Type;
                if (Prop(target, a.Value) is not { } p) Err(a, $"{target?.Name} has no property {a.Value}"); else if (e.Attribute("Value") is { } sv) Value(p.PropertyType, sv.Value, target, sv, $"{target.Name}.{a.Value}");
            }
            else if (an == "TargetType") Resolve(P, a.Value, a);
            else if (a.Value.StartsWith("{x:Bind")) unchecked_.Add($"{e.Name.LocalName}.{an} = {a.Value}");
            else if (type == null) Emit(a, Regex.IsMatch(a.Value, @"^On[A-Z]\w*$") ? $"{v}.{an} += this.{a.Value};" : $"_ = {v}.{an};");
            else if (Event(type, an) != null) { events++; Emit(a, $"{v}.{an} += this.{a.Value};"); }
            else if (Prop(type, an) is { } p) { if (p.GetSetMethod() == null) Err(a, $"{type.Name}.{an} cannot be set"); Value(p.PropertyType, a.Value, type.Name == "Style" ? Resolve(P, (string)e.Attribute("TargetType"), a).Type : type, a, $"{type.Name}.{an}"); }
            else Err(a, $"{type.Name} has no property or event {an}");
        }
        // Children: a property element, or the content property.
        string content = null; for (var t = type; t != null && content == null; t = t.BaseType) content = t.GetCustomAttributesData().Where(c => c.AttributeType.Name == "ContentPropertyAttribute").SelectMany(c => c.NamedArguments.Select(q => q.TypedValue.Value as string).Concat(c.ConstructorArguments.Select(q => q.Value as string))).FirstOrDefault(s => s != null);
        void Child(Type into, XElement c, string what, int count)
        {
            Walk(c);
            var ct = c.Name.NamespaceName == XX ? null : Resolve(c.Name.NamespaceName, c.Name.LocalName, c).Type;
            if (into == null || ct == null) return;
            if (!Fits(into, ct) && !Collection(into)) Err(c, $"{what} takes a {into.Name}, not a {ct.Name}");
            else if (count > 1 && !Collection(into)) Err(c, $"{what} takes one child");
        }
        var inner = e.Elements().Where(c => !c.Name.LocalName.Contains('.')).ToList();
        foreach (var c in e.Elements().Where(c => c.Name.LocalName.Contains('.')))
        {
            var pn = c.Name.LocalName.Split('.')[1]; var p = type == null ? null : Prop(type, pn);
            if (type != null && p == null) { Err(c, $"{type.Name} has no property {pn}"); continue; }
            foreach (var k in c.Elements()) Child(p?.PropertyType, k, c.Name.LocalName, c.Elements().Count());
        }
        if (inner.Count > 0 && type != null && type.Name != "ResourceDictionary" && !Collection(type))
        {
            if (content == null) Err(e, $"{type.Name} takes no children");
            else foreach (var c in inner) Child(Prop(type, content)?.PropertyType, c, $"{type.Name}.{content}", inner.Count);
        }
        else foreach (var c in inner) Walk(c);
    }
    Walk(doc.Root);
    if (cls == null) { Err(doc.Root, "no x:Class"); continue; }
    var (rt, rn) = Resolve(doc.Root.Name.NamespaceName, doc.Root.Name.LocalName, doc.Root);
    var dot = cls.LastIndexOf('.');
    File.WriteAllText(Path.Combine(outDir, cls[(dot + 1)..] + ".g.cs"), $$"""
        // <auto-generated/>
        #pragma warning disable CS0169, CS0649, CS0414, CS0219
        namespace {{cls[..dot]}}
        {
            partial class {{cls[(dot + 1)..]}} : {{rn}}
            {
        {{fields}}        public void InitializeComponent() { }
                private void XamlCheck()
                {
        {{body}}        }
            }
        }
        """);
}
// Keys looked up in code.
foreach (var f in Directory.GetFiles(app, "*.cs", SearchOption.AllDirectories))
{
    var lines = File.ReadAllLines(f); cur = f;
    for (var i = 0; i < lines.Length; i++) foreach (Match m in Regex.Matches(lines[i], "(?:Resources\\[|Look\\()([^\\])]*)[\\])]"))
        foreach (Match s in Regex.Matches(m.Groups[1].Value, "\"(\\w+)\"")) { keysUsed++; if (!keys.ContainsKey(s.Groups[1].Value)) { errors++; Console.WriteLine($"{f}({i + 1},{m.Index + 1}): error XAMLCHK: no resource with the key {s.Groups[1].Value}"); } }
}
Console.WriteLine($"xaml-check: {files.Length} files, {elements} elements, {attributes} attributes, {events} event handlers, {keysUsed} key uses ({fromWinUI} keys in WinUI), {errors} errors");
foreach (var u in unchecked_) Console.WriteLine("  not checked: " + u);
return errors == 0 ? 0 : 1;
