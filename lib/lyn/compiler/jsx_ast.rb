# frozen_string_literal: true

module Lyn
  module Compiler
    module JsxAst
      VOID_TAGS = %w[
        area base br col embed hr img input link meta param source track wbr
      ].freeze

      # code_line: the line an expression's code starts on (after any line breaks following its "{")
      AttrNode = Struct.new(:name, :kind, :value, :line, :col, :code_line, keyword_init: true)
      ElementNode = Struct.new(:tag, :attrs, :children, :line, :col, keyword_init: true)
      ComponentNode = Struct.new(:name, :attrs, :children, :line, :col, keyword_init: true)
      FragmentNode = Struct.new(:children, :line, :col, keyword_init: true)
      TextNode = Struct.new(:text, :line, :col, keyword_init: true)
      ExprNode = Struct.new(:code, :line, :col, :code_line, keyword_init: true)
    end
  end
end
